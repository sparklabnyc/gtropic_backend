# Package imports --------------------------------------------------------------
suppressPackageStartupMessages({
  library(here)
  library(argparse)
  library(dplyr)
  library(exactextractr)
  library(ncdf4)
  library(readr)
  library(sf)
  library(terra)
})
source(here("src", "helpers", "utils.R"))
source(here("src", "helpers", "precip", "precip_utils.R"))
init_logging("4i")
terra::terraOptions(progress = 0)
options(exactextractr.progress = FALSE)

# ERA5 (single levels) grid step. Masked ADM2s are filled from the ERA5 cell
# whose centre is nearest to a point inside the ADM2.
era5_step_deg <- 0.25

# Argument parsing -------------------------------------------------------------
parser <- ArgumentParser(
  description = paste(
    "Derive the static ERA5-Land land-sea mask and list the ADM2s that it",
    "masks out entirely (every grid cell they touch is NaN), i.e. the ADM2s",
    "that can never get an ERA5-Land precipitation value. These are filled",
    "from the nearest ERA5 cell downstream (k_download_era5_backup.py)."
  )
)
parser$add_argument(
  "--adm2",
  default = here(raw_dir, "geoBoundariesCGAZ_ADM2.geojson"),
  metavar = "PATH",
  help = "ADM2 boundaries (same file f_extract_precip_by_adm2.R uses)."
)
parser$add_argument(
  "--rebuild",
  action = "store_true",
  help = "Re-derive even if the mask outputs already exist."
)
args <- parser$parse_args()

# Data directories -------------------------------------------------------------
mask_dir <- here("data", "intermediate", "04_precip", "era5land_mask")
valid_tif <- file.path(mask_dir, "valid_cells.tif")
masked_csv <- file.path(mask_dir, "masked_adm2.csv")
reference_csv <- here("data", "reference", "adm2_all_precip_missing.csv")
dir.create(mask_dir, recursive = TRUE, showWarnings = FALSE)

if (file.exists(masked_csv) && file.exists(valid_tif) && !isTRUE(args$rebuild)) {
  log_info("Mask outputs already exist in {mask_dir}; skipping (use --rebuild)")
  quit(save = "no", status = 0)
}

# Helper fns -------------------------------------------------------------------
first_raw_nc <- function() {
  files <- sort(list.files(
    precip_nc_dir,
    pattern = "^era5_p_daily_.*\\.nc$", recursive = TRUE, full.names = TRUE
  ))
  if (length(files) == 0) NULL else files[[1]]
}

#' 1 where ERA5-Land has a value, 0 where it is NaN (sea mask).
load_valid_cells <- function(nc_file) {
  if (!is.null(nc_file)) {
    log_info("Reading ERA5-Land mask from {nc_file}")
    r <- load_nc_stack(nc_file)[[1]]
    valid <- ifel(is.na(r), 0L, 1L)
    names(valid) <- "valid"
    writeRaster(valid, valid_tif, overwrite = TRUE, datatype = "INT1U")
    return(rast(valid_tif))
  }
  if (file.exists(valid_tif)) {
    log_info("No raw ERA5-Land NetCDF found; reusing {valid_tif}")
    return(rast(valid_tif))
  }
  log_error("No ERA5-Land NetCDF and no saved valid_cells.tif to derive the mask from")
  quit(save = "no", status = 1)
}

snap_to_era5 <- function(x) round(x / era5_step_deg) * era5_step_deg

# Same Code -> Entity mapping (and overrides) as
# pop_and_adm2/e_process_adm2_metadata.R; disputed areas keep "Disputed".
who_entities <- function(codes) {
  who_key <- read_csv(here(raw_dir, "who-regions.csv"), show_col_types = FALSE)
  overrides <- c(
    TWN = "Taiwan", VCT = "Saint Vincent and the Grenadines",
    GRL = "Greenland", XKX = "Republic of Kosovo",
    LIE = "Liechtenstein", VAT = "Vatican City State"
  )
  entity <- coalesce(unname(overrides[codes]), who_key$Entity[match(codes, who_key$Code)])
  coalesce(entity, ifelse(grepl("^[0-9]+$", codes), "Disputed", codes))
}

# Mask -------------------------------------------------------------------------
valid <- load_valid_cells(first_raw_nc())

log_info("Loading ADM2 boundaries from {args$adm2}")
adm2_sf <- st_read(args$adm2, quiet = TRUE)

# Same cells exact_extract uses in f (coverage_fraction > 0): an ADM2 is
# masked iff none of the cells it touches has an ERA5-Land value, which is
# exactly when f's weighted_mean comes out NA on every hour.
log_info("Counting touched / valid ERA5-Land cells for {nrow(adm2_sf)} ADM2s")
cells <- exact_extract(
  valid, adm2_sf,
  fun = function(df) {
    df <- df[df$coverage_fraction > 0, , drop = FALSE]
    data.frame(
      n_cells_touched = nrow(df),
      n_valid_cells = sum(df$value == 1, na.rm = TRUE)
    )
  },
  summarize_df = TRUE,
  progress = FALSE
)

no_cells <- cells$n_cells_touched == 0
if (any(no_cells)) {
  log_error(paste(
    "{sum(no_cells)} ADM2(s) touch no grid cell at all (geometry problem):",
    "{paste(head(adm2_sf$shapeID[no_cells], 10), collapse = ', ')}"
  ))
  quit(save = "no", status = 1)
}

is_masked <- cells$n_valid_cells == 0
masked_sf <- adm2_sf[is_masked, ]
log_info("{nrow(masked_sf)} ADM2(s) fall entirely in the ERA5-Land mask")

# A point guaranteed to lie inside each polygon. Planar on lon/lat is fine
# here: these ADM2s are smaller than one grid cell.
old_s2 <- suppressMessages(sf_use_s2(FALSE))
pts <- suppressMessages(suppressWarnings(
  st_coordinates(st_point_on_surface(st_make_valid(st_geometry(masked_sf))))
))
suppressMessages(sf_use_s2(old_s2))

masked <- tibble(
  ADM2_ID = masked_sf$shapeID,
  ADM2_NAME = masked_sf$shapeName,
  ADM2_GROUP = masked_sf$shapeGroup,
  WHO_ENTITY = who_entities(masked_sf$shapeGroup),
  LON = pts[, "X"],
  LAT = pts[, "Y"],
  n_cells_touched = cells$n_cells_touched[is_masked],
  n_valid_cells = cells$n_valid_cells[is_masked],
  ERA5_CELL_LON = wrap_lon(snap_to_era5(pts[, "X"])),
  ERA5_CELL_LAT = pmin(pmax(snap_to_era5(pts[, "Y"]), -90), 90)
) |>
  arrange(WHO_ENTITY, ADM2_NAME, ADM2_ID)

write_csv(masked, masked_csv)
log_info(
  "Wrote {masked_csv} ({nrow(masked)} ADM2s, ",
  "{nrow(distinct(masked, ERA5_CELL_LON, ERA5_CELL_LAT))} unique ERA5 cells)"
)

# Compare with the frozen list from issue #47 ---------------------------------
if (file.exists(reference_csv)) {
  ref_ids <- read_csv(reference_csv, show_col_types = FALSE)$ADM2_ID
  added <- setdiff(masked$ADM2_ID, ref_ids)
  removed <- setdiff(ref_ids, masked$ADM2_ID)
  if (length(added) + length(removed) == 0) {
    log_info("Mask matches the reference list ({length(ref_ids)} ADM2s)")
  } else {
    log_warn(paste(
      "Mask differs from the reference list: {length(added)} added",
      "({paste(head(added, 10), collapse = ', ')}),",
      "{length(removed)} removed ({paste(head(removed, 10), collapse = ', ')})"
    ))
  }
}
