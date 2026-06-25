# Package imports --------------------------------------------------------------
suppressPackageStartupMessages({
  library(here)
  library(argparse)
  library(dplyr)
  library(exactextractr)
  library(future)
  library(furrr)
  library(readr)
})
source(here("src", "utils.R"))
init_logging("03")
options(exactextractr.progress = FALSE)
terra::terraOptions(progress = 0)

# Argument parsing -------------------------------------------------------------
parser <- ArgumentParser(
  description = paste(
    "Calculate population-weighted centroids for each ADM2 region",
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
    "Lower values (200-500) reduce peak memory use; higher values (500-2000)",
    "are faster if RAM allows. Default: 1000."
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

max_workers <- parallelly::availableCores() %/% 2L

if (args$num_workers > max_workers) {
  log_warn(paste(
    "num_workers={args$num_workers} exceeds {max_workers}",
    "(half of the {parallelly::availableCores()} cores available).",
    "Lowering to {max_workers} to prevent speed degradation and memory issues."
  ))
  args$num_workers <- max_workers
}

chunk_size <- args$chunk_size
num_workers <- args$num_workers

# Data directories -------------------------------------------------------------
output_dir <- here(int_dir, "03_pop_centroids")
dir.create(output_dir, recursive = TRUE, showWarnings = FALSE)

# Helper fns -------------------------------------------------------------------
#' Calculate population-weighted centroids for a single year
#'
#' Loads a population raster, computes coordinate-weighted extraction across
#' ADM2 polygons in chunks, and writes CSV of centroids to \code{output_dir}.
#' For polygons where total population is zero, coordinates fall back to the
#' geometric centroid supplied via \code{geo_centers}.
#'
#' @param pop_file   Character. Full path to a \code{.tif} population raster.
#'   The year is parsed from the filename via \code{get_year_from_path()}.
#' @param adm2_geojson An \code{sf} data frame of ADM2 polygons. Must contain
#'   columns \code{shapeID}, \code{shapeGroup}, and \code{shapeName}.
#' @param geo_centers A data frame with columns \code{shapeID}, \code{cen_x},
#'   and \code{cen_y} giving geometric centroids used as fallbacks when a
#'   polygon's total pop is zero (i.e. \code{weighted_x}/\code{weighted_y}
#'   would be \code{NaN}).
#' @param output_dir  Character. Directory in which to write the output CSV,
#'   named \code{<year>.csv}.
#' @param chunk_size  Integer. Number of ADM2 polygons to extract per chunk.
#'   Smaller values lower peak memory; larger values improve throughput when RAM
#'   allows. Default \code{2000}.
#'
#' @return Invisibly returns \code{NULL}. The side-effect is a CSV written to
#'   \code{file.path(output_dir, paste0(year, ".csv"))} with columns:
#'   \describe{
#'     \item{shapeID}{ADM2 shape identifier.}
#'     \item{country}{ISO country code (\code{shapeGroup}).}
#'     \item{adm2}{ADM2 region name.}
#'     \item{pop}{Total population within the polygon.}
#'     \item{weighted_x}{Population-weighted longitude, or geometric centroid
#'       longitude if total population is zero.}
#'     \item{weighted_y}{Population-weighted latitude, or geometric centroid
#'       latitude if total population is zero.}
#'   }
#'
#' @examples
#' \dontrun{
#' process_year(
#'   pop_file = "data/intermediate/01_interpolated_pop_data/1980.tif",
#'   adm2_geojson = adm2_sf,
#'   geo_centers = geo_centers_df,
#'   output_dir = "data/intermediate/03_pop_centroids/",
#'   chunk_size = 500L
#' )
#' }
process_year <- function(
  pop_file,
  adm2_geojson,
  geo_centers,
  output_dir,
  chunk_size
) {
  options(exactextractr.progress = FALSE)
  terra::terraOptions(progress = 0)
  # Load raster
  pop_raster <- terra::rast(pop_file)
  names(pop_raster) <- "pop"
  year <- get_year_from_path(pop_file)

  # Precompute coordinate-weighted rasters (once)
  wx <- pop_raster * terra::init(pop_raster, "x")
  wy <- pop_raster * terra::init(pop_raster, "y")

  # Optional: force disk-backed rasters (safer for large data)
  # wx <- terra::writeRaster(wx, tempfile(fileext = ".tif"), overwrite=TRUE) # nolint
  # wy <- terra::writeRaster(wy, tempfile(fileext = ".tif"), overwrite=TRUE) # nolint

  # Create chunk indices
  n <- nrow(adm2_geojson)

  starts <- seq(1, n, by = chunk_size)
  idx <- lapply(starts, function(s) s:min(s + chunk_size - 1, n))

  # Process chunks
  results_list <- lapply(idx, function(i) {
    admin_chunk <- adm2_geojson[i, ]

    sum_pop <- exact_extract(pop_raster, admin_chunk, "sum", progress = FALSE)
    sum_wx <- exact_extract(wx, admin_chunk, "sum", progress = FALSE)
    sum_wy <- exact_extract(wy, admin_chunk, "sum", progress = FALSE)

    data.frame(
      shapeID = admin_chunk$shapeID,
      country = admin_chunk$shapeGroup,
      adm2 = admin_chunk$shapeName,
      pop = sum_pop,
      weighted_x = sum_wx / sum_pop,
      weighted_y = sum_wy / sum_pop
    )
  })

  results_df <- do.call(rbind, results_list)

  results_repl0_df <- results_df |>
    left_join(geo_centers, by = "shapeID") |>
    mutate(
      weighted_x = coalesce(weighted_x, cen_x),
      weighted_y = coalesce(weighted_y, cen_y)
    ) |>
    select(-cen_x, -cen_y)

  write_csv(results_repl0_df, here(output_dir, paste0(year, ".csv")))
  invisible(NULL)
}

# Load data and set file paths -------------------------------------------------
adm2_geojson <- sf::st_read(
  here(raw_dir, "geoBoundariesCGAZ_ADM2.geojson"),
  quiet = TRUE
)

# Create geo_centers as fallback when an ADM2's final pop is 0
valid_geoms <- adm2_geojson |> filter(sf::st_is_valid(geometry))
made_valid_geoms <- adm2_geojson |>
  filter(!sf::st_is_valid(geometry)) |>
  mutate(geometry = sf::st_make_valid(geometry)) |>
  filter(sf::st_is_valid(geometry))
adm2_valid <- rbind(valid_geoms, made_valid_geoms)
adm2_valid$centroid <- sf::st_centroid(adm2_valid$geometry)
centroid_coords <- sf::st_coordinates(adm2_valid$centroid)
adm2_valid$cen_x <- centroid_coords[, 1]
adm2_valid$cen_y <- centroid_coords[, 2]
geo_centers <- adm2_valid |>
  sf::st_drop_geometry() |>
  select(shapeID, cen_x, cen_y)

pop_dir <- here(int_dir, "01_interpolated_pop_data")
pop_files <- sort(list.files(pop_dir, pattern = "\\.tif$", full.names = TRUE))

# Build & filter jobs ----------------------------------------------------------
# Skip files whose CSVs already exist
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
results <- future_map(pending_files, function(pop_file) {
  year <- get_year_from_path(pop_file)
  tryCatch(
    {
      process_year(pop_file, adm2_geojson, geo_centers, output_dir, chunk_size)
      list(year = year, ok = TRUE, error = NULL)
    },
    error = function(e) {
      list(year = year, ok = FALSE, error = conditionMessage(e))
    }
  )
}, .options = furrr_options(seed = TRUE), .progress = FALSE)

# Log from main process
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
  log_info("centroid calculation completed for all years")
}
