# Package imports --------------------------------------------------------------
suppressPackageStartupMessages({
  library(here)
  library(argparse)
  library(arrow)
  library(dplyr)
  library(future)
  library(furrr)
  library(readr)
})
source(here("src", "helpers", "utils.R"))
init_logging("4g")

# Argument parsing -------------------------------------------------------------
parser <- ArgumentParser(
  description = paste(
    "Collect per-date precipitation CSVs from",
    "data/intermediate/04_precip/f_extract_precip_by_adm2",
    "into yearly hourly parquets under",
    "data/intermediate/04_precip/g_hourly_precip_data_per_year."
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
precip_csv_dir <- here(
  "data", "intermediate", "04_precip", "f_extract_precip_by_adm2"
)
output_dir <- here(
  "data", "intermediate", "04_precip", "g_hourly_precip_data_per_year"
)
dir.create(output_dir, recursive = TRUE, showWarnings = FALSE)

hourly_cols <- paste0("hour_", seq(0, 23, by = 1), "_cm")
output_hourly_cols <- paste0("hour_", seq(0, 23, by = 1), "_mm")
output_cols <- c("shapeID", output_hourly_cols, "date")

# Helper fns -------------------------------------------------------------------
precip_csv_date <- function(path) {
  file_name <- basename(path)
  date_str <- sub(
    "^precip_(\\d{4})_(\\d{2})_(\\d{2})\\.csv$", "\\1-\\2-\\3", file_name
  )

  if (identical(date_str, file_name)) {
    stop(
      "Invalid precipitation CSV filename: ", path,
      ". Expected precip_YYYY_MM_DD.csv"
    )
  }

  record_date <- as.Date(date_str, format = "%Y-%m-%d")

  if (is.na(record_date)) {
    stop("Invalid precipitation CSV date in filename: ", path)
  }

  record_date
}

read_precip_csv <- function(path) {
  record_date <- precip_csv_date(path)
  df <- read_csv(path, show_col_types = FALSE)
  missing_cols <- setdiff(c("shapeID", hourly_cols), names(df))

  if (length(missing_cols) > 0) {
    stop(
      path, " missing required columns: ", paste(missing_cols, collapse = ", ")
    )
  }

  out <- df |> select(shapeID, all_of(hourly_cols))
  out[hourly_cols] <- lapply(out[hourly_cols], function(x) x * 10)
  names(out) <- c("shapeID", output_hourly_cols)
  out$date <- record_date
  out[, output_cols]
}

#' Collect hourly precipitation CSVs for one UTC year into a parquet file.
#'
#' Reads all daily CSVs for \code{year} from
#' \code{data/intermediate/04_precip/f_extract_precip_by_adm2/<year>/},
#' converts hourly precipitation from cm to mm, and writes a gzip-compressed
#' parquet to
#' data/intermediate/04_precip/g_hourly_precip_data_per_year/<year>.parquet
#'
#' @param year Integer. Calendar year to process.
#'
#' @return Invisibly returns \code{NULL}. Side-effect: writes one parquet file.
gen_hourly_precip_data <- function(year) {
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
  hourly_df <- bind_rows(lapply(csv_files, read_precip_csv))

  log_info("  * Writing hourly parquet for {year} in mm...")
  tmp_file <- tempfile(pattern = paste0(year, "_"), tmpdir = output_dir)
  on.exit(unlink(tmp_file), add = TRUE)

  arrow::write_parquet(hourly_df, tmp_file, compression = "gzip")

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
      gen_hourly_precip_data(y)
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
  log_info("hourly precipitation parquet generation complete for all years")
}
