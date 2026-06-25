# Package imports --------------------------------------------------------------
suppressPackageStartupMessages({
  library(argparse)
  library(dplyr)
  library(future)
  library(furrr)
  library(here)
  library(readr)
})
source(here("src", "utils.R"))
init_logging("02")
terra::terraOptions(progress = 0)

# Argument parsing -------------------------------------------------------------
parser <- ArgumentParser(
  description = paste(
    "Calculate population totals for each ADM2 region",
    "across all interpolated population raster files."
  )
)
parser$add_argument(
  "--num_workers",
  type = "integer",
  default = 1L,
  metavar = "N",
  help = paste(
    "Number of parallel workers for processing raster files.",
    "1 (default) runs sequentially. Values > 1 use a multisession plan.",
    "Automatically capped at floor(availableCores() / 2) to prevent",
    "memory exhaustion and speed degradation."
  )
)

args <- parser$parse_args()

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
output_dir <- here(int_dir, "02_pop_data_by_adm2")
loss_dir <- here(int_dir, "02_pop_data_loss")
dir.create(output_dir, recursive = TRUE, showWarnings = FALSE)
dir.create(loss_dir, recursive = TRUE, showWarnings = FALSE)

# Load data and set file paths -------------------------------------------------
adm2_geojson <- sf::st_read(
  here(raw_dir, "geoBoundariesCGAZ_ADM2.geojson"),
  quiet = TRUE
)

pop_dir <- here(int_dir, "01_interpolated_pop_data")
pop_files <- sort(list.files(pop_dir, pattern = "\\.tif$", full.names = TRUE))

# Helper fns -------------------------------------------------------------------
#' Calculate population totals for a single year
#'
#' Loads one interpolated raster, extracts weighted population totals for all
#' ADM2 polygons, writes the per-year ADM2 CSV, and writes a per-year loss CSV.
process_year <- function(pop_file, adm2_geojson, output_dir, loss_dir) {
  options(exactextractr.progress = FALSE)
  terra::terraOptions(progress = 0)

  pop_raster <- terra::rast(pop_file)
  year <- get_year_from_path(pop_file)
  layer_name <- names(pop_raster)[1]
  countries <- unique(adm2_geojson$shapeGroup)

  results_list <- list()
  skipped <- character(0)

  for (ctry in countries) {
    borders <- adm2_geojson |> dplyr::filter(shapeGroup == ctry)

    country_result <- tryCatch(
      {
        pop <- terra::extract(pop_raster, borders, weights = TRUE) |>
          dplyr::group_by(ID) |>
          dplyr::summarise(
            pop = sum(.data[[layer_name]] * weight, na.rm = TRUE),
            .groups = "drop"
          )

        borders_df <- borders |>
          sf::st_drop_geometry() |>
          dplyr::mutate(ID = dplyr::row_number())

        pop |>
          dplyr::left_join(borders_df, by = "ID") |>
          dplyr::transmute(
            year = year,
            shapeID = shapeID,
            country = shapeGroup,
            adm2 = shapeName,
            pop = pop
          )
      },
      error = function(e) {
        skipped <<- c(skipped, paste0(ctry, ": ", conditionMessage(e)))
        NULL
      }
    )

    if (!is.null(country_result)) {
      results_list[[length(results_list) + 1L]] <- country_result
    }
  }

  results_df <- if (length(results_list) > 0) {
    dplyr::bind_rows(results_list)
  } else {
    dplyr::tibble(
      year = integer(),
      shapeID = character(),
      country = character(),
      adm2 = character(),
      pop = double()
    )
  }

  out_csv <- here(output_dir, paste0(year, ".csv"))
  write_csv(results_df, out_csv)

  total <- terra::global(pop_raster, fun = "sum", na.rm = TRUE)[[1]]
  kept <- sum(results_df$pop, na.rm = TRUE)
  loss_df <- dplyr::tibble(
    year = year,
    total = total,
    kept = kept,
    loss = total - kept,
    loss_pct = if (isTRUE(total == 0)) NA_real_ else (1 - kept / total) * 100
  )

  write_csv(loss_df, here(loss_dir, paste0(year, ".csv")))

  list(
    year = year,
    ok = TRUE,
    error = NULL,
    skipped = skipped,
    loss = loss_df
  )
}

# Build & filter jobs ----------------------------------------------------------
# Skip files whose CSVs already exist.
already_done <- vapply(pop_files, function(f) {
  file.exists(here(output_dir, paste0(get_year_from_path(f), ".csv")))
}, logical(1))
pending_files <- pop_files[!already_done]

log_info("{sum(already_done)}/{length(pop_files)} output files already exist")
log_info("{length(pending_files)} files to generate")

# Set parallel plan from CLI args ----------------------------------------------
# Switch to plan(sequential) for debugging.
if (num_workers > 1L) {
  plan(multisession, workers = num_workers)
  log_info("using {num_workers} workers (multisession)")
} else {
  plan(sequential)
  log_info("using 1 worker (sequential)")
}

# Run in parallel --------------------------------------------------------------
results <- future_map(
  pending_files,
  function(pop_file) {
    year <- get_year_from_path(pop_file)

    tryCatch(
      {
        process_year(pop_file, adm2_geojson, output_dir, loss_dir)
      },
      error = function(e) {
        list(
          year = year,
          ok = FALSE,
          error = conditionMessage(e),
          skipped = character(0),
          loss = NULL
        )
      }
    )
  },
  .options = furrr_options(seed = TRUE),
  .progress = FALSE
)

# Log from main process --------------------------------------------------------
purrr::walk(results, function(r) {
  if (r$ok) {
    if (length(r$skipped) > 0L) {
      log_warn(
        "year {r$year} skipped countries: {paste(r$skipped, collapse = '; ')}"
      )
    }
    log_info("year {r$year} complete")
  } else {
    log_error("year {r$year} failed: {r$error}")
  }
})

failed <- Filter(function(r) !r$ok, results)
if (length(failed) > 0L) {
  failed_years <- sapply(failed, `[[`, "year")
  log_error(
    "{length(failed)} year(s) failed: {paste(failed_years, collapse = ', ')}"
  )
}

# Bind per-year loss outputs ---------------------------------------------------
loss_files <- sort(
  list.files(loss_dir, pattern = "^[0-9]{4}\\.csv$", full.names = TRUE)
)
all_years_loss <- if (length(loss_files) > 0L) {
  dplyr::bind_rows(lapply(loss_files, function(f) {
    read_csv(f, show_col_types = FALSE)
  }))
} else {
  dplyr::tibble(
    year = integer(),
    total = double(),
    kept = double(),
    loss = double(),
    loss_pct = double()
  )
}

write_csv(all_years_loss, here(loss_dir, "all_years_loss.csv"))

if (length(failed) > 0L) {
  quit(status = 1)
} else {
  log_info("population totals calculation completed for all years")
}
