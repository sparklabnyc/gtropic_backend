# Package imports --------------------------------------------------------------
suppressPackageStartupMessages({
  library(here)
  library(argparse)
  library(dplyr)
  library(exactextractr)
  library(future)
  library(furrr)
  library(ncdf4)
  library(readr)
  library(sf)
  library(terra)
})
source(here("src", "utils.R"))
init_logging("6f")
terra::terraOptions(progress = 0)
options(exactextractr.progress = FALSE)

# Argument parsing -------------------------------------------------------------
parser <- ArgumentParser(
  description = paste(
    "Extract hourly ERA5-Land precipitation to per-ADM2 CSVs.",
    "Produces one CSV per date with area-weighted mean (cm) and",
    "volumetric sum (m^3) for each ADM2 polygon."
  )
)
parser$add_argument(
  "--start_date",
  type = "character",
  required = TRUE,
  metavar = "YYYY-MM-DD",
  help = "First date to process (inclusive)."
)
parser$add_argument(
  "--end_date",
  type = "character",
  required = TRUE,
  metavar = "YYYY-MM-DD",
  help = "Last date to process (inclusive)."
)
parser$add_argument(
  "--num_workers",
  type = "integer",
  default = 1L,
  metavar = "N",
  help = paste(
    "Number of parallel workers for processing dates.",
    "1 (default) runs sequentially. Values > 1 use a multisession plan.",
    "Automatically capped at floor(availableCores() / 2) to prevent",
    "memory exhaustion and speed degradation."
  )
)

args <- parser$parse_args()

start_date <- as.Date(args$start_date)
end_date <- as.Date(args$end_date)

if (start_date > end_date) {
  log_error("start_date must be on or before end_date")
  quit(status = 1)
}

max_workers <- parallelly::availableCores() %/% 2L

if (args$num_workers > max_workers) {
  log_warn(paste(
    "num_workers={args$num_workers} exceeds {max_workers}",
    "(half of the {parallelly::availableCores()} cores available).",
    "Lowering to {max_workers} to prevent speed degradation and memory issues."
  ))
  args$num_workers <- max_workers
}

num_workers <- args$num_workers

# Data directories -------------------------------------------------------------
precip_nc_dir <- here("data", "raw", "era5_precip")
output_dir <- here("data", "intermediate", "06_precip")
dir.create(output_dir, recursive = TRUE, showWarnings = FALSE)

# Helper fns -------------------------------------------------------------------
nc_path <- function(current_date) {
  file.path(
    precip_nc_dir,
    format(current_date, "%Y"),
    sprintf("era5_p_daily_%s.nc", format(current_date, "%Y-%m-%d"))
  )
}

precip_csv_path <- function(current_date) {
  file.path(
    output_dir,
    format(current_date, "%Y"),
    sprintf("precip_%s.csv", format(current_date, "%Y_%m_%d"))
  )
}

load_precip_raster <- function(current_date) {
  nc_file <- nc_path(current_date)
  if (!file.exists(nc_file)) {
    return(NULL)
  }

  nc <- nc_open(nc_file)
  dat <- ncvar_get(nc, "tp")
  nc_close(nc)

  n_times <- dim(dat)[3]
  r_list <- lapply(seq_len(n_times), function(i) {
    rast(t(dat[, , i]), extent = ext(-180, 180, -90, 90), crs = "EPSG:4326")
  })

  r_stack <- rast(r_list)
  names(r_stack) <- sprintf(
    "era5_p_daily_%s_%d", format(current_date, "%Y-%m-%d"), seq_len(n_times)
  )
  r_stack
}

#' Extract area-weighted precipitation for all ADM2 polygons for one date.
#'
#' Loads the ERA5-Land total precipitation raster stack for \code{current_date},
#' runs \code{exact_extract} with area weights, and writes a CSV to
#' \code{data/intermediate/06_precip/<year>/precip_<YYYY_MM_DD>.csv}.
#' Each row is one ADM2 polygon;
#' columns are \code{shapeID} plus \code{hour_<H>_cm} (area-weighted mean,
#' metres → cm) and \code{hour_<H>_vol_m3} (area-weighted sum) for each of
#' the 8 three-hourly ERA5-Land time steps (H = 0, 3, …, 21).
#'
#' @param current_date Date. The date to process.
#' @param adm2_sf      An \code{sf} data frame of ADM2 polygons. Must contain
#'   column \code{shapeID}.
#'
#' @return Invisibly returns \code{NULL}. Side-effect: writes a CSV file.
extract_precip_for_date <- function(current_date, adm2_sf) {
  terra::terraOptions(progress = 0)
  options(exactextractr.progress = FALSE)

  r_stack <- load_precip_raster(current_date)
  if (is.null(r_stack)) {
    log_warn("NetCDF not found for {current_date}, skipping")
    return(invisible(NULL))
  }

  extracted <- exact_extract(
    x        = r_stack,
    y        = adm2_sf,
    weights  = "area",
    fun      = c("weighted_mean", "weighted_sum"),
    progress = FALSE
  )

  hrs <- seq(0, 21, by = 3)
  result <- data.frame(shapeID = adm2_sf$shapeID)

  for (i in seq_along(hrs)) {
    hr <- hrs[i]
    date_str <- format(current_date, "%Y-%m-%d")
    mean_col <- paste0("weighted_mean.era5_p_daily_", date_str, "_", i)
    sum_col <- paste0("weighted_sum.era5_p_daily_", date_str, "_", i)

    if (!(mean_col %in% names(extracted))) {
      log_warn(
        "Layer {mean_col} not found for {current_date}, skipping hour {hr}"
      )
      next
    }

    result[[paste0("hour_", hr, "_cm")]] <- extracted[[mean_col]] * 100
    result[[paste0("hour_", hr, "_vol_m3")]] <- extracted[[sum_col]]
  }

  out_path <- precip_csv_path(current_date)
  dir.create(dirname(out_path), recursive = TRUE, showWarnings = FALSE)
  write_csv(result, out_path)
  invisible(NULL)
}

# Load shared spatial data -----------------------------------------------------
log_info("Loading ADM2 boundaries...")
adm2_sf <- sf::st_read(
  here(raw_dir, "geoBoundariesCGAZ_ADM2.geojson"),
  quiet = TRUE
)

# Build & filter jobs ----------------------------------------------------------
all_dates <- seq.Date(start_date, end_date, by = "day")

already_done <- vapply(
  all_dates, function(d) file.exists(precip_csv_path(d)), logical(1)
)
pending_dates <- all_dates[!already_done]

log_info("{sum(already_done)} / {length(all_dates)} output files already exist")
log_info("{length(pending_dates)} dates to process")

# Run in parallel --------------------------------------------------------------
if (num_workers > 1L) {
  plan(multisession, workers = num_workers)
  log_info("using {num_workers} workers (multisession)")
} else {
  plan(sequential)
  log_info("using 1 worker (sequential)")
}

results <- future_map(pending_dates, function(d) {
  tryCatch(
    {
      extract_precip_for_date(d, adm2_sf)
      list(date = d, ok = TRUE, error = NULL)
    },
    error = function(e) list(date = d, ok = FALSE, error = conditionMessage(e))
  )
}, .options = furrr_options(seed = TRUE), .progress = FALSE)

plan(sequential)

purrr::walk(results, function(r) {
  if (r$ok) {
    log_info("date {r$date} complete")
  } else {
    log_error("date {r$date} failed: {r$error}")
  }
})

failed <- Filter(function(r) !r$ok, results)
if (length(failed) > 0) {
  failed_dates <- sapply(failed, `[[`, "date")
  log_error(
    "{length(failed)} date(s) failed: {paste(failed_dates, collapse = ', ')}"
  )
  quit(status = 1)
} else {
  log_info("precipitation extraction complete for all dates")
}
