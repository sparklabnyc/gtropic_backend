# Package imports --------------------------------------------------------------
suppressPackageStartupMessages({
  library(argparse)
  library(dplyr)
  library(exactextractr)
  library(here)
  library(readr)
})
source(here("src", "utils.R"))
init_logging("1b")
options(exactextractr.progress = FALSE)
terra::terraOptions(progress = 0)

# Argument parsing -------------------------------------------------------------
parser <- ArgumentParser(
  description = paste(
    "Calculate population totals for each ADM2 region",
    "across all interpolated population raster files."
  )
)
parser$add_argument(
  "--chunk_size",
  type = "integer",
  default = 2000L,
  metavar = "N",
  help = paste(
    "Number of ADM2 polygons processed per chunk during raster extraction.",
    "Lower values reduce peak memory use; higher values are faster if RAM",
    "allows. Default: 2000."
  )
)

args <- parser$parse_args()
chunk_size <- args$chunk_size

if (is.na(chunk_size) || chunk_size < 1L) {
  log_error("chunk_size must be a positive integer")
  quit(status = 1)
}

# Data directories -------------------------------------------------------------
output_dir <- here(int_dir, "01_pop_data", "b_pop_data_by_adm2")
loss_dir <- here(int_dir, "01_pop_data", "b_pop_data_loss")
dir.create(output_dir, recursive = TRUE, showWarnings = FALSE)
dir.create(loss_dir, recursive = TRUE, showWarnings = FALSE)

# Load data and set file paths -------------------------------------------------
adm2_geojson <- sf::st_read(
  here(raw_dir, "geoBoundariesCGAZ_ADM2.geojson"),
  quiet = TRUE
)

pop_dir <- here(int_dir, "01_pop_data", "a_interpolated_pop_rasters")
pop_files <- sort(list.files(pop_dir, pattern = "\\.tif$", full.names = TRUE))

# Helper fns -------------------------------------------------------------------
#' Calculate population totals for a single year
#'
#' Loads one interpolated raster, extracts exact weighted population totals for
#' ADM2 polygons in chunks, writes the per-year ADM2 parquet, and writes a
#' per-year loss CSV.
process_year <- function(
  pop_file,
  adm2_geojson,
  output_dir,
  loss_dir,
  chunk_size
) {
  options(exactextractr.progress = FALSE)
  terra::terraOptions(progress = 0)

  pop_raster <- terra::rast(pop_file)
  year <- get_year_from_path(pop_file)

  results_list <- list()
  skipped <- character(0)

  n <- nrow(adm2_geojson)
  starts <- seq(1, n, by = chunk_size)
  idx <- lapply(starts, function(s) s:min(s + chunk_size - 1L, n))

  for (chunk_id in seq_along(idx)) {
    i <- idx[[chunk_id]]
    admin_chunk <- adm2_geojson[i, ]

    chunk_result <- tryCatch(
      {
        pop <- exact_extract(
          x = pop_raster,
          y = admin_chunk,
          fun = "sum",
          progress = FALSE
        )

        data.frame(
          shapeID = admin_chunk$shapeID,
          country = admin_chunk$shapeGroup,
          adm2 = admin_chunk$shapeName,
          pop = pop
        )
      },
      error = function(e) {
        skipped <<- c(
          skipped,
          paste0(
            "chunk ", chunk_id,
            " rows ", min(i), "-", max(i),
            ": ", conditionMessage(e)
          )
        )
        NULL
      }
    )

    if (!is.null(chunk_result)) {
      results_list[[length(results_list) + 1L]] <- chunk_result
    }
  }

  results_df <- if (length(results_list) > 0) {
    dplyr::bind_rows(results_list)
  } else {
    dplyr::tibble(
      shapeID = character(),
      country = character(),
      adm2 = character(),
      pop = double()
    )
  }

  out_path <- here(output_dir, paste0(year, ".parquet"))
  arrow::write_parquet(results_df, out_path, compression = "gzip")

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
# Skip files whose parquets already exist.
already_done <- vapply(pop_files, function(f) {
  file.exists(here(output_dir, paste0(get_year_from_path(f), ".parquet")))
}, logical(1))
pending_files <- pop_files[!already_done]

log_info("{sum(already_done)}/{length(pop_files)} output files already exist")
log_info("{length(pending_files)} files to generate")

# Run sequentially -------------------------------------------------------------
log_info("using sequential chunked extraction with chunk_size={chunk_size}")

results <- lapply(
  pending_files,
  function(pop_file) {
    year <- get_year_from_path(pop_file)

    tryCatch(
      {
        process_year(pop_file, adm2_geojson, output_dir, loss_dir, chunk_size)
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
  }
)

# Log from main process --------------------------------------------------------
purrr::walk(results, function(r) {
  if (r$ok) {
    if (length(r$skipped) > 0L) {
      purrr::walk(r$skipped, function(skipped_chunk) {
        log_warn("year {r$year} skipped {skipped_chunk}")
      })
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
