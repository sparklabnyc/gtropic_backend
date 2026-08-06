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
init_logging("1c")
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
    "are faster if RAM allows. Default: 2000."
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
output_dir <- here(int_dir, "01_pop", "c_pop_centroids")
metadata_dir <- here(final_dir, "metadata")
dir.create(output_dir, recursive = TRUE, showWarnings = FALSE)
dir.create(metadata_dir, recursive = TRUE, showWarnings = FALSE)

# Helper fns -------------------------------------------------------------------
write_adm2_metadata <- function(adm2_geojson) {
  who_key <- here(raw_dir, "who-regions.csv") |>
    read_csv(show_col_types = FALSE) |>
    rename(who_region = `World regions according to WHO`) |>
    mutate(who_region = stringr::str_remove(who_region, " \\(WHO\\)"))

  adm2_metadata <- adm2_geojson |>
    sf::st_drop_geometry() |>
    rename(
      ADM2_ID = shapeID,
      ADM2_NAME = shapeName,
      Code = shapeGroup
    ) |>
    select(ADM2_ID, ADM2_NAME, Code) |>
    distinct() |>
    left_join(who_key, by = "Code") |>
    select(-any_of("Year")) |>
    mutate(
      who_region = case_when(
        Code == "TWN" ~ "Western Pacific",
        Code == "VCT" ~ "Americas",
        Code == "GRL" | Code == "XKX" | Code == "LIE" ~ "Europe",
        Entity == "Gaza Strip" |
          Entity == "West Bank" ~ "Eastern Mediterranean",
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
    ) |>
    transmute(
      ADM2_ID,
      ADM2_NAME,
      ADM2_GROUP = Code,
      WHO_ENTITY = Entity,
      WHO_REGION = who_region
    )

  arrow::write_parquet(
    adm2_metadata,
    here(metadata_dir, "adm2.parquet"),
    compression = "gzip"
  )
}

#' Calculate population-weighted centroids for a single year.
process_year <- function(
  pop_file,
  adm2_geojson,
  geo_centers,
  output_dir,
  chunk_size
) {
  options(exactextractr.progress = FALSE)
  terra::terraOptions(progress = 0)

  pop_raster <- terra::rast(pop_file)
  names(pop_raster) <- "pop"
  year <- get_year_from_path(pop_file)

  # Population-weighted spherical (unit-vector) mean. Each cell becomes a unit
  # vector on the sphere and the weighted vector sum is converted back to
  # lat/lon, so both coordinates come out of a single average rather than two
  # independent 1-D means. That removes the +/-180 seam -- an arithmetic mean
  # of longitude puts Fiji's Cakaudrove 3,285 km out into the Coral Sea -- and
  # it subsumes the cos(latitude) meridian-convergence weighting that the US
  # Census Bureau centre-of-population formula applies to longitude. Away from
  # the antimeridian it reduces to that formula; across it, it stays correct.
  lat_rad <- terra::init(pop_raster, "y") * (pi / 180)
  lon_rad <- terra::init(pop_raster, "x") * (pi / 180)
  cos_lat <- cos(lat_rad)
  wx <- pop_raster * cos_lat * cos(lon_rad)
  wy <- pop_raster * cos_lat * sin(lon_rad)
  wz <- pop_raster * sin(lat_rad)

  n <- nrow(adm2_geojson)
  starts <- seq(1, n, by = chunk_size)
  idx <- lapply(starts, function(s) s:min(s + chunk_size - 1, n))

  results_list <- lapply(idx, function(i) {
    admin_chunk <- adm2_geojson[i, ]

    sum_pop <- exact_extract(pop_raster, admin_chunk, "sum", progress = FALSE)
    sum_x <- exact_extract(wx, admin_chunk, "sum", progress = FALSE)
    sum_y <- exact_extract(wy, admin_chunk, "sum", progress = FALSE)
    sum_z <- exact_extract(wz, admin_chunk, "sum", progress = FALSE)

    # Read both coordinates off the resultant vector. Longitude is its
    # direction in the equatorial plane; latitude is its elevation above that
    # plane, so longitudinal spread shrinks sqrt(x^2 + y^2) and nudges the
    # latitude poleward -- the coupling a pair of independent 1-D means misses.
    # atan2(0, 0) is 0, which would silently park a zero-population ADM2 at
    # (0, 0), so NA both and let the geometric-centroid fallback below take it.
    weighted_lon <- atan2(sum_y, sum_x) / (pi / 180)
    weighted_lat <- atan2(sum_z, sqrt(sum_x^2 + sum_y^2)) / (pi / 180)
    degenerate <- !is.finite(sum_pop) | sum_pop <= 0
    weighted_lon[degenerate] <- NA_real_
    weighted_lat[degenerate] <- NA_real_

    data.frame(
      shapeID = admin_chunk$shapeID,
      pop = sum_pop,
      weighted_x = weighted_lon,
      weighted_y = weighted_lat
    )
  })

  results_df <- do.call(rbind, results_list)

  output_df <- results_df |>
    left_join(geo_centers, by = "shapeID") |>
    mutate(
      weighted_x = coalesce(weighted_x, cen_x),
      weighted_y = coalesce(weighted_y, cen_y)
    ) |>
    transmute(
      ADM2_ID = shapeID,
      POP = pop,
      POP_CENTROID_LON = weighted_x,
      POP_CENTROID_LAT = weighted_y
    )

  arrow::write_parquet(
    output_df,
    here(output_dir, paste0(year, ".parquet")),
    compression = "gzip"
  )
  invisible(NULL)
}

# Load data and set file paths -------------------------------------------------
adm2_geojson <- sf::st_read(
  here(raw_dir, "geoBoundariesCGAZ_ADM2.geojson"),
  quiet = TRUE
)

write_adm2_metadata(adm2_geojson)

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

pop_dir <- here(int_dir, "01_pop", "a_interpolated_pop_rasters")
pop_files <- sort(list.files(pop_dir, pattern = "\\.tif$", full.names = TRUE))

# Build & filter jobs ----------------------------------------------------------
# Skip files whose parquets already exist
already_done <- vapply(pop_files, function(f) {
  file.exists(here(output_dir, paste0(get_year_from_path(f), ".parquet")))
}, logical(1))
pending_files <- pop_files[!already_done]

log_info("{sum(already_done)}/{length(pop_files)} output files already exist")
log_info("{length(pending_files)} files to generate")

# Set parallel plan from CLI args ----------------------------------------------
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
      # terra holds each year's derived rasters as temp files until the session
      # ends, so a full 47-year run accumulates them and exhausts the disk part
      # way through. Release them here to cap scratch at one year's worth.
      gc()
      terra::tmpFiles(remove = TRUE)
      list(year = year, ok = TRUE, error = NULL)
    },
    error = function(e) {
      list(year = year, ok = FALSE, error = conditionMessage(e))
    }
  )
}, .options = furrr_options(seed = TRUE), .progress = FALSE)

plan(sequential)

# Log from main process --------------------------------------------------------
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
