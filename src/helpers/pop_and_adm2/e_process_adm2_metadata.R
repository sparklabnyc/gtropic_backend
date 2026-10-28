# Package imports --------------------------------------------------------------
suppressPackageStartupMessages({
  library(argparse)
  library(arrow)
  library(dplyr)
  library(here)
  library(readr)
  library(sf)
})
source(here("src", "helpers", "utils.R"))
init_logging("1e")

# Argument parsing -------------------------------------------------------------
parser <- ArgumentParser(
  description = paste(
    "Generate ADM2 lookup metadata plus full and simplified ADM2 GeoParquet",
    "metadata files from geoBoundaries CGAZ ADM2 geometry."
  )
)
parser$add_argument(
  "--simplify_tolerance",
  type = "double",
  default = 0.02,
  metavar = "DEGREES",
  help = paste(
    "Tolerance in decimal degrees passed to sf::st_simplify() for",
    "metadata/adm2_geometry_simplified.parquet. Default: 0.02."
  )
)
parser$add_argument(
  "--overwrite",
  action = "store_true",
  help = "Overwrite existing ADM2 metadata and geometry parquet files."
)
args <- parser$parse_args()

# Data directories -------------------------------------------------------------
metadata_dir <- here(final_dir, "metadata")
dir.create(metadata_dir, recursive = TRUE, showWarnings = FALSE)
adm2_path <- here(metadata_dir, "adm2.parquet")
full_path <- here(metadata_dir, "adm2_geometry.parquet")
simplified_path <- here(metadata_dir, "adm2_geometry_simplified.parquet")

if (
  file.exists(adm2_path) &&
    file.exists(full_path) &&
    file.exists(simplified_path) &&
    !isTRUE(args$overwrite)
) {
  log_info("ADM2 metadata outputs already exist; skipping.")
  quit(save = "no", status = 0)
}

# Helpers ----------------------------------------------------------------------
write_adm2_lookup <- function(adm2_geojson) {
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
    ) |>
    arrange(WHO_ENTITY, ADM2_NAME)

  arrow::write_parquet(
    adm2_metadata,
    adm2_path,
    compression = "gzip"
  )
}

write_geoparquet <- function(adm2_geometry, output_path) {
  temp_geojson <- tempfile(fileext = ".geojson")
  on.exit(unlink(temp_geojson), add = TRUE)

  sf::st_write(
    adm2_geometry,
    temp_geojson,
    driver = "GeoJSON",
    delete_dsn = TRUE,
    quiet = TRUE
  )

  command_output <- system2(
    "python",
    c(
      here("src", "helpers", "write_geoparquet.py"),
      "--input",
      temp_geojson,
      "--output",
      output_path
    ),
    stdout = TRUE,
    stderr = TRUE
  )
  status <- attr(command_output, "status")

  if (!is.null(status) && status != 0) {
    log_error(paste(command_output, collapse = "\n"))
    stop("GeoParquet writer failed.")
  }
}

# Load and normalize geometry --------------------------------------------------
log_info("Reading geoBoundaries CGAZ ADM2 geometry...")
adm2_geojson <- sf::st_read(
  here(raw_dir, "geoBoundariesCGAZ_ADM2.geojson"),
  quiet = TRUE
)

log_info("Writing ADM2 lookup metadata...")
write_adm2_lookup(adm2_geojson)

old_s2 <- sf::sf_use_s2(FALSE)
on.exit(sf::sf_use_s2(old_s2), add = TRUE)

adm2_geometry <- adm2_geojson |>
  st_transform(4326) |>
  transmute(ADM2_ID = shapeID, geometry = geometry)

invalid_full <- !sf::st_is_valid(adm2_geometry)
if (any(invalid_full)) {
  log_warn(paste(
    "Repairing {sum(invalid_full)} invalid full-resolution",
    "geometries..."
  ))
  adm2_geometry$geometry[invalid_full] <- sf::st_make_valid(
    adm2_geometry$geometry[invalid_full]
  )
}

if (any(!sf::st_is_valid(adm2_geometry))) {
  stop("Full-resolution ADM2 geometry still contains invalid geometries.")
}

log_info("Writing full-resolution ADM2 GeoParquet...")
write_geoparquet(adm2_geometry, full_path)

# Simplify and validate --------------------------------------------------------
log_info(paste(
  "Simplifying ADM2 geometry with sf::st_simplify(",
  "dTolerance = {args$simplify_tolerance}, preserveTopology = TRUE,",
  "sf_use_s2(FALSE))..."
))
log_info(paste(
  "The expected sf longitude/latitude warning may appear here;",
  "dTolerance is intentionally interpreted in decimal degrees for this",
  "display-oriented simplified metadata file."
))
simplified <- adm2_geometry |>
  mutate(
    geometry = sf::st_simplify(
      geometry,
      dTolerance = args$simplify_tolerance,
      preserveTopology = TRUE
    )
  )

invalid_simplified <- !sf::st_is_valid(simplified)
if (any(invalid_simplified)) {
  log_warn(paste(
    "Repairing {sum(invalid_simplified)} invalid simplified",
    "geometries..."
  ))
  simplified$geometry[invalid_simplified] <- sf::st_make_valid(
    simplified$geometry[invalid_simplified]
  )
}

if (any(!sf::st_is_valid(simplified))) {
  stop("Simplified ADM2 geometry contains invalid geometries.")
}

if (!setequal(adm2_geometry$ADM2_ID, simplified$ADM2_ID)) {
  stop("Simplified ADM2 geometry dropped or added ADM2_ID values.")
}

log_info("Writing simplified ADM2 GeoParquet...")
write_geoparquet(simplified, simplified_path)

adm2_mb <- file.info(adm2_path)$size / (1024^2)
full_mb <- file.info(full_path)$size / (1024^2)
simplified_mb <- file.info(simplified_path)$size / (1024^2)
log_info("ADM2 lookup metadata size: {round(adm2_mb, 1)} MiB")
log_info("Full ADM2 geometry size: {round(full_mb, 1)} MiB")
log_info("Simplified ADM2 geometry size: {round(simplified_mb, 1)} MiB")
log_info("ADM2 metadata generation complete.")
