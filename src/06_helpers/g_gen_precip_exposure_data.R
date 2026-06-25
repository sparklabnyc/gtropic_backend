# Package imports --------------------------------------------------------------
suppressPackageStartupMessages({
  library(here)
  library(argparse)
  library(dplyr)
  library(future)
  library(furrr)
  library(readr)
})
source(here("src", "utils.R"))
init_logging("6g")

# Argument parsing -------------------------------------------------------------
parser <- ArgumentParser(
  description = paste(
    "Aggregate per-date precipitation CSVs from data/intermediate/06_precip",
    "into annual exposure parquets under data/final/precip.",
    "Computes two exposure metrics per ADM2 per day:",
    "total daily precipitation (cm) and peak hourly precipitation (cm),",
    "then joins with the ADM2 and WHO region key."
  )
)
parser$add_argument(
  "--start_year",
  type = "integer",
  required = TRUE,
  metavar = "YYYY",
  help = "First year to process (inclusive)."
)
parser$add_argument(
  "--end_year",
  type = "integer",
  required = TRUE,
  metavar = "YYYY",
  help = "Last year to process (inclusive)."
)
parser$add_argument(
  "--num_workers",
  type = "integer",
  default = 1L,
  metavar = "N",
  help = paste(
    "Number of parallel workers for processing years.",
    "1 (default) runs sequentially. Values > 1 use a multisession plan.",
    "Automatically capped at floor(availableCores() / 2) to prevent",
    "memory exhaustion and speed degradation."
  )
)

args <- parser$parse_args()

if (args$start_year > args$end_year) {
  log_error("start_year must be on or before end_year")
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
precip_csv_dir <- here("data", "intermediate", "06_precip")
output_dir <- here("data", "final", "precip")
dir.create(output_dir, recursive = TRUE, showWarnings = FALSE)

# Load shared keys -------------------------------------------------------------
log_info("Loading ADM2 and WHO region keys...")
who_key <- here(raw_dir, "who-regions.csv") |>
  read_csv(show_col_types = FALSE) |>
  rename(who_region = `World regions according to WHO`) |>
  mutate(who_region = stringr::str_remove(who_region, " \\(WHO\\)"))

adm2_key <- here(raw_dir, "geoBoundariesCGAZ_ADM2.geojson") |>
  sf::read_sf() |>
  rename(Code = shapeGroup, adm2_id = shapeID) |>
  sf::st_drop_geometry() |>
  select(adm2_id, Code, shapeName) |>
  distinct() |>
  left_join(who_key, by = "Code") |>
  select(-Year) |>
  mutate(
    who_region = case_when(
      Code == "TWN" ~ "Western Pacific",
      Code == "VCT" ~ "Americas",
      Code == "GRL" | Code == "XKX" | Code == "LIE" ~ "Europe",
      Entity == "Gaza Strip" | Entity == "West Bank" ~ "Eastern Mediterranean",
      TRUE ~ who_region
    ),
    Entity = case_when(
      Code == "TWN" ~ "Taiwan",
      Code == "VCT" ~ "Saint Vincent and the Grenadines",
      Code == "GRL" ~ "Greenland",
      Code == "XKX" ~ "Republic of Kosovo",
      Code == "LIE" ~ "Liechtenstein",
      Code == "VAT" ~ "Vatican City State",
      TRUE ~ Entity
    )
  )

# Helper fns -------------------------------------------------------------------
#' Aggregate per-date precipitation CSVs for a single year into a parquet file.
#'
#' Reads all daily CSVs for \code{year} from
#' \code{data/intermediate/06_precip/<year>/}, computes two exposure metrics per
#' ADM2 per day, joins with the ADM2 + WHO key, and writes a gzip-compressed
#' parquet to \code{data/final/precip/<year>.parquet}.
#'
#' The two exposure metrics are:
#' \describe{
#'   \item{daily_precip_cm}{Sum of all hourly area-weighted mean precipitation
#'     values across the day. Captures total cumulative exposure.}
#'   \item{peak_hourly_cm}{Maximum single-hour area-weighted mean precipitation
#'     across the day. Captures rainfall intensity.}
#' }
#'
#' @param year Integer. Calendar year to process.
#'
#' @return Invisibly returns \code{NULL}. Side-effect: writes
#'   \code{data/final/precip/<year>.parquet}.
gen_precip_exposure <- function(year) {
  year_dir <- file.path(precip_csv_dir, as.character(year))
  output_path <- file.path(output_dir, paste0(year, ".parquet"))
  csv_files <- sort(
    list.files(year_dir, pattern = "\\.csv$", full.names = TRUE)
  )

  if (length(csv_files) == 0) {
    log_warn("No CSV files found for year {year}, skipping")
    return(invisible(NULL))
  }

  log_info("  * Reading {length(csv_files)} daily CSVs for {year}...")
  hourly_cols <- paste0("hour_", seq(0, 21, by = 3), "_cm")

  daily_records <- lapply(csv_files, function(f) {
    file_name <- basename(f)
    date_str <- sub(
      "^precip_(\\d{4})_(\\d{2})_(\\d{2})\\.csv$", "\\1-\\2-\\3", file_name
    )

    if (identical(date_str, file_name)) {
      stop(
        "Invalid precipitation CSV filename: ", f,
        ". Expected precip_YYYY_MM_DD.csv"
      )
    }

    record_date <- as.Date(date_str, format = "%Y-%m-%d")

    if (is.na(record_date)) {
      stop("Invalid precipitation CSV date in filename: ", f)
    }

    df <- read_csv(f, show_col_types = FALSE)
    present_hrs <- intersect(hourly_cols, names(df))

    df |>
      select(shapeID, all_of(present_hrs)) |>
      rename(adm2_id = shapeID) |>
      mutate(
        date = record_date,
        daily_precip_cm = rowSums(pick(all_of(present_hrs)), na.rm = TRUE),
        peak_hourly_cm = do.call(
          pmax, c(as.list(pick(all_of(present_hrs))), list(na.rm = TRUE))
        )
      ) |>
      select(adm2_id, date, daily_precip_cm, peak_hourly_cm)
  })

  log_info("  * Joining with ADM2 key and writing parquet for {year}...")
  exposure_df <- bind_rows(daily_records) |>
    left_join(adm2_key, by = "adm2_id")

  tmp_file <- tempfile(pattern = paste0(year, "_"), tmpdir = output_dir)
  on.exit(unlink(tmp_file), add = TRUE)

  arrow::write_parquet(exposure_df, tmp_file, compression = "gzip")

  if (file.exists(output_path)) {
    unlink(output_path)
  }

  if (!file.rename(tmp_file, output_path)) {
    stop("Failed to replace parquet for ", year)
  }

  invisible(NULL)
}

# Build & filter jobs ----------------------------------------------------------
all_years <- seq(args$start_year, args$end_year)

log_info("{length(all_years)} years to regenerate")

# Run in parallel --------------------------------------------------------------
if (num_workers > 1L) {
  plan(multisession, workers = num_workers)
  log_info("using {num_workers} workers (multisession)")
} else {
  plan(sequential)
  log_info("using 1 worker (sequential)")
}

results <- future_map(all_years, function(y) {
  tryCatch(
    {
      gen_precip_exposure(y)
      list(year = y, ok = TRUE, error = NULL)
    },
    error = function(e) list(year = y, ok = FALSE, error = conditionMessage(e))
  )
}, .options = furrr_options(seed = TRUE), .progress = FALSE)

plan(sequential)

purrr::walk(results, function(r) {
  if (r$ok) {
    log_info("year {r$year} complete")
  } else {
    log_error("year {r$year} failed: {r$error}")
  }
})

failed <- Filter(function(r) !r$ok, results)
if (length(failed) > 0) {
  failed_years <- sapply(failed, `[[`, "year")
  log_error(
    "{length(failed)} year(s) failed: {paste(failed_years, collapse = ', ')}"
  )
  quit(status = 1)
} else {
  log_info("precipitation exposure generation complete for all years")
}
