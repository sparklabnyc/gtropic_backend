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
source(here("src", "helpers", "utils.R"))
init_logging("4f")
terra::terraOptions(progress = 0)
options(exactextractr.progress = FALSE)

# ERA5-Land total_precipitation is accumulated since the start of each daily
# forecast cycle, not an instantaneous per-hour value. The value archived
# under 00:00 of day D is the last accumulation step of day D-1's cycle, not
# a fresh reset; the true reset lands one hour later, at 01:00. Tolerate tiny
# negative diffs (float noise) silently; anything past this is a real problem
# (missing/misaligned file) and gets logged instead of silently clipped.
negative_warn_threshold_cm <- -0.005 # ~0.05 mm

# World hourly rainfall record is ~305mm (Holt, Missouri, 1947); 400mm/hour
# is well past any verified observation, so a corrected value at or above
# this is almost certainly a pipeline defect (e.g. a missed de-accumulation
# boundary), not real rain. Flagged, not clipped, so it stays visible for
# investigation rather than silently disappearing.
world_record_threshold_cm <- 40 # 400 mm/hour

# Argument parsing -------------------------------------------------------------
parser <- ArgumentParser(
  description = paste(
    "Extract de-accumulated hourly ERA5-Land precipitation to per-ADM2 CSVs.",
    "ERA5-Land total_precipitation is accumulated since the start of each",
    "forecast cycle, so raw values are differenced across consecutive hours",
    "(and across the previous day's reset boundary) before being written.",
    "Produces one CSV per date with area-weighted mean (cm) for each ADM2",
    "polygon."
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

max_workers <- max(1L, parallelly::availableCores() %/% 2L)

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
output_dir <- here(
  "data", "intermediate", "04_precip", "f_extract_precip_by_adm2"
)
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

#' Raster extent from NetCDF cell-centre coordinates.
#'
#' The lon/lat values in the ERA5 files are cell centres, but terra's extent
#' is the outer cell edges: pad each side by half the grid step. Using the
#' centres as edges squeezes the grid and misplaces cells by up to half a cell.
#'
#' @param lon,lat Numeric. Cell-centre coordinates from the NetCDF dimensions.
#'
#' @return A SpatExtent.
grid_extent <- function(lon, lat) {
  dx <- abs(lon[2] - lon[1]) / 2
  dy <- abs(lat[2] - lat[1]) / 2
  ext(min(lon) - dx, max(lon) + dx, min(lat) - dy, max(lat) + dy)
}

load_precip_raster <- function(current_date) {
  nc_file <- nc_path(current_date)
  if (!file.exists(nc_file)) {
    return(NULL)
  }

  nc <- nc_open(nc_file)
  dat <- ncvar_get(nc, "tp")
  lon <- nc$dim[["longitude"]]$vals
  lat <- nc$dim[["latitude"]]$vals
  nc_close(nc)

  n_times <- dim(dat)[3]
  r_list <- lapply(seq_len(n_times), function(i) {
    rast(t(dat[, , i]),
      extent = grid_extent(lon, lat),
      crs = "EPSG:4326"
    )
  })

  r_stack <- rast(r_list)
  if (xmax(r_stack) > 180) r_stack <- rotate(r_stack)
  names(r_stack) <- sprintf(
    "era5_p_daily_%s_%d", format(current_date, "%Y-%m-%d"), seq_len(n_times)
  )
  r_stack
}

#' Load only the last accumulated time step of the previous day's NetCDF.
#'
#' Used as the boundary value to de-accumulate the current day's hour 0,
#' since hour 0's raw value is actually the tail end of the previous day's
#' forecast cycle. Reads only the final time slice (not the whole file) to
#' avoid loading a full extra day's raster into memory.
#'
#' @param current_date Date. The date being processed.
#'
#' @return A single-layer SpatRaster, or \code{NULL} if the previous day's
#'   NetCDF is not available.
load_prev_day_last_layer <- function(current_date) {
  prev_date <- current_date - 1
  nc_file <- nc_path(prev_date)
  if (!file.exists(nc_file)) {
    return(NULL)
  }

  nc <- nc_open(nc_file)
  lon <- nc$dim[["longitude"]]$vals
  lat <- nc$dim[["latitude"]]$vals
  n_times <- nc$var[["tp"]]$varsize[3]
  dat_last <- ncvar_get(
    nc, "tp",
    start = c(1, 1, n_times), count = c(-1, -1, 1)
  )
  nc_close(nc)

  r <- rast(t(dat_last),
    extent = grid_extent(lon, lat),
    crs = "EPSG:4326"
  )
  if (xmax(r) > 180) r <- rotate(r)
  names(r) <- sprintf("era5_p_prevday_last_%s", format(prev_date, "%Y-%m-%d"))
  r
}

#' Clip near-zero negative de-accumulation diffs, warn on larger ones.
#'
#' @param values Numeric matrix/vector of de-accumulated hourly values (cm).
#' @param current_date Date. Used only for the warning message.
#'
#' @return \code{values} with negatives clipped to 0; \code{NA} preserved.
clip_negative <- function(values, current_date) {
  bad <- values < negative_warn_threshold_cm
  bad[is.na(bad)] <- FALSE
  if (any(bad)) {
    log_warn(paste0(
      "{sum(bad)} ADM2/hour cell(s) at {current_date} had a de-accumulated ",
      "diff below {negative_warn_threshold_cm} cm ",
      "(min = {round(min(values[bad], na.rm = TRUE), 4)}); clipping to 0"
    ))
  }
  pmax(values, 0)
}

#' Log any de-accumulated hourly value at or above the world hourly rainfall
#' record, without altering the value.
#'
#' @param values       Numeric matrix of de-accumulated hourly values (cm),
#'   ADM2 x hour.
#' @param shape_ids    Character vector of ADM2 shapeIDs, aligned to rows of
#'   \code{values}.
#' @param hrs          Integer vector of hour labels, aligned to columns of
#'   \code{values}.
#' @param current_date Date. Used only for the warning message.
#'
#' @return Invisibly returns \code{NULL}.
check_world_record <- function(values, shape_ids, hrs, current_date) {
  extreme <- which(values >= world_record_threshold_cm, arr.ind = TRUE)
  if (nrow(extreme) == 0) {
    return(invisible(NULL))
  }

  max_val <- max(values[extreme], na.rm = TRUE)
  worst <- extreme[which.max(values[extreme]), ]
  log_error(paste0(
    "{nrow(extreme)} ADM2/hour cell(s) at {current_date} exceed the ",
    "{world_record_threshold_cm} cm/hour ({world_record_threshold_cm * 10} ",
    "mm/hour) world-record threshold. Worst: shapeID ",
    "{shape_ids[worst[\"row\"]]}, hour {hrs[worst[\"col\"]]}, ",
    "{round(max_val, 2)} cm/hour. Likely a pipeline defect, not real rain."
  ))
  invisible(NULL)
}

#' Extract area-weighted, de-accumulated precipitation for all ADM2 polygons
#' for one date.
#'
#' Loads the ERA5-Land total precipitation raster stack for \code{current_date}
#' plus the previous day's last accumulated time step, runs
#' \code{exact_extract} with area weights once over the combined stack, then
#' de-accumulates the resulting per-ADM2 means: \code{hour_0 = raw_today[0] -
#' raw_prevday[last]} (diff across the true reset boundary), \code{hour_1 =
#' raw_today[1]} (the fresh reset step, used as-is), and \code{hour_h =
#' raw_today[h] - raw_today[h-1]} for h >= 2. Since area-weighted mean is
#' linear, differencing the extracted per-ADM2 means is equivalent to
#' differencing the raw rasters first and extracting after, so this is done
#' at the (much cheaper) ADM2 level. Writes a CSV to
#' \code{data/intermediate/04_precip/f_extract_precip_by_adm2/<year>/}
#' as \code{precip_<YYYY_MM_DD>.csv}.
#' Each row is one ADM2 polygon;
#' columns are \code{shapeID} plus \code{hour_<H>_cm} (de-accumulated,
#' area-weighted mean, metres → cm) for each of the 24 hourly ERA5-Land time
#' steps (H = 0, …, 23).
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

  prev_layer <- load_prev_day_last_layer(current_date)
  has_prev <- !is.null(prev_layer)
  if (!has_prev) {
    log_warn(paste0(
      "Previous day's NetCDF not found for {current_date - 1}; hour 0 for ",
      "{current_date} cannot be corrected across the reset boundary and ",
      "will use the raw (uncorrected) accumulated value"
    ))
  }

  combined_stack <- if (has_prev) c(prev_layer, r_stack) else r_stack

  extracted <- exact_extract(
    x        = combined_stack,
    y        = adm2_sf,
    weights  = "area",
    fun      = "weighted_mean",
    progress = FALSE
  )

  date_str <- format(current_date, "%Y-%m-%d")
  n_adm2 <- nrow(adm2_sf)
  hrs <- seq(0, 23, by = 1)

  raw_cm <- matrix(NA_real_, nrow = n_adm2, ncol = length(hrs))
  for (i in seq_along(hrs)) {
    mean_col <- paste0("weighted_mean.era5_p_daily_", date_str, "_", i)
    if (!(mean_col %in% names(extracted))) {
      log_warn(
        "Layer {mean_col} not found for {current_date}, skipping hour {hrs[i]}"
      )
      next
    }
    raw_cm[, i] <- extracted[[mean_col]] * 100
  }

  prev_last_cm <- rep(NA_real_, n_adm2)
  if (has_prev) {
    prev_mean_col <- paste0("weighted_mean.", names(prev_layer))
    if (prev_mean_col %in% names(extracted)) {
      prev_last_cm <- extracted[[prev_mean_col]] * 100
    }
  }

  corrected_cm <- matrix(NA_real_, nrow = n_adm2, ncol = length(hrs))
  corrected_cm[, 1] <- ifelse(
    is.na(prev_last_cm), raw_cm[, 1], raw_cm[, 1] - prev_last_cm
  )
  if (ncol(raw_cm) >= 2) {
    corrected_cm[, 2] <- raw_cm[, 2]
  }
  if (ncol(raw_cm) >= 3) {
    for (i in 3:ncol(raw_cm)) {
      corrected_cm[, i] <- raw_cm[, i] - raw_cm[, i - 1]
    }
  }

  corrected_cm <- clip_negative(corrected_cm, current_date)
  check_world_record(corrected_cm, adm2_sf$shapeID, hrs, current_date)

  result <- data.frame(shapeID = adm2_sf$shapeID)
  for (i in seq_along(hrs)) {
    result[[paste0("hour_", hrs[i], "_cm")]] <- corrected_cm[, i]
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
