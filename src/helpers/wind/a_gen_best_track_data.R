# Package imports --------------------------------------------------------------
suppressPackageStartupMessages({
  library(here)
  library(argparse)
  library(collapse)
  library(dplyr)
  library(furrr)
  library(future)
  library(lubridate)
  library(readr)
  library(sp)
  library(stormwindmodel)
})
source(here("src", "helpers", "utils.R"))
init_logging("2a")

# Argument parsing -------------------------------------------------------------
parser <- ArgumentParser(
  description = paste(
    "Generate best storm track data."
  )
)
parser$add_argument(
  "--max_storm_dist_km",
  type = "integer",
  default = 250L,
  metavar = "N",
  help = paste(
    "The maximum distance (in km) a storm may be from its closest ADM2",
    "to be included in the resulting wind exposure dataset."
  )
)
parser$add_argument(
  "--num_workers",
  type = "integer",
  default = parallelly::availableCores() %/% 2L,
  metavar = "N",
  help = paste(
    "Number of parallel workers for processing storms in a given year",
    "1 runs sequentially. Values > 1 use a multisession plan.",
    "Automatically capped at floor(availableCores() / 2) (default) to prevent",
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

max_storm_dist_km <- args$max_storm_dist_km
num_workers <- args$num_workers

# Data directories -------------------------------------------------------------
output_dir <- here(int_dir, "02_wind", "a_best_track_data")
storm_tracks_dir <- here(final_dir, "02_wind", "storm_tracks")
dir.create(output_dir, recursive = TRUE, showWarnings = FALSE)
dir.create(storm_tracks_dir, recursive = TRUE, showWarnings = FALSE)

# Load data and set file paths -------------------------------------------------
log_info("Reading in ibtracs data...")
ibtracs_col_names <- here(raw_dir, "ibtracs.since1980.list.v04r01.csv") |>
  read_csv(n_max = 0, show_col_types = FALSE) |>
  names()

ibtracs_df <- here(raw_dir, "ibtracs.since1980.list.v04r01.csv") |>
  read_csv(skip = 2, col_names = ibtracs_col_names, col_types = cols(
    USA_LAT = col_double(),
    USA_LON = col_double(),
    USA_WIND = col_double(),
    USA_PRES = col_double(),
    USA_RMW = col_double()
  )) |>
  group_by(SID) |>
  mutate(
    STORM_GENESIS_DATE_UTC = as.Date(min(ISO_TIME, na.rm = TRUE)),
    start_year = year(STORM_GENESIS_DATE_UTC)
  ) |>
  ungroup() |>
  mutate(
    storm_id = paste0(
      tools::toTitleCase(tolower(NAME)), "-", SEASON
    ),
    date = format(ISO_TIME, "%Y%m%d%H%M")
  ) |>
  rename(
    latitude = USA_LAT,
    longitude = USA_LON,
    wind = USA_WIND,
    unique_identifier = SID,
    usa_atcf_id = USA_ATCF_ID
  ) |>
  filter(if_all(
    c(
      unique_identifier, storm_id, usa_atcf_id, start_year, date,
      latitude, longitude, wind, STORM_GENESIS_DATE_UTC
    ),
    ~ !is.na(.x)
  ))

centroid_dir <- here(int_dir, "01_pop", "c_pop_centroids")
centroid_files <- sort(list.files(
  centroid_dir,
  pattern = "\\.parquet$", full.names = TRUE
))

# Helper fns -------------------------------------------------------------------
gen_track_data <- function(centroid_file) {
  year <- get_year_from_path(centroid_file)

  log_info("Generating track data for {year}...")

  adm2_points <- arrow::read_parquet(centroid_file) |>
    rename(
      gridid = ADM2_ID,
      glat = POP_CENTROID_LAT,
      glon = POP_CENTROID_LON
    ) |>
    select(gridid, glat, glon)

  log_info("  * Filtering storms (>= 2 obs, >=1 wind radius for {year})...")
  hurr_tracks_sub <- ibtracs_df |>
    filter(start_year == year) |>
    group_by(unique_identifier) |>
    filter(n() >= 2) |>
    ungroup()

  log_info("  * Interpolating storm tracks to every 15min...")
  hurr_tracks_interp <- hurr_tracks_sub |>
    mutate(date_time = ymd_hm(date)) |>
    # unwrap_lon() below and first(date_time) both depend on row order, so make
    # the chronological ordering explicit rather than inheriting IBTrACS's.
    arrange(unique_identifier, date_time) |>
    group_by(unique_identifier) |>
    mutate(
      start_time = first(date_time),
      track_time = difftime(date_time, first(date_time), units = "hours"),
      track_time_simple = as.numeric(track_time)
    ) |>
    ungroup() |>
    group_by(
      unique_identifier, storm_id, usa_atcf_id,
      STORM_GENESIS_DATE_UTC, start_time
    ) |>
    tidyr::nest() |>
    mutate(
      interp_time = purrr::map(data, ~ seq(
        from = first(.x$track_time_simple),
        to = last(.x$track_time_simple),
        by = 0.25
      )),
      # Interpolate lat/lon w/natural cubic splines. Longitude is unwrapped
      # first: raw IBTrACS longitudes jump 179.9 -> -179.8 at the antimeridian,
      # and a spline through that discontinuity sweeps across the whole globe.
      # The result is deliberately left unwrapped -- tclon is never written out,
      # and every consumer of it (spDists, the bearing atan2) works on longitude
      # differences inside trig fns, so a +/-360 offset is immaterial.
      interp_lat = purrr::map2(data, interp_time, ~ interpolate_spline(
        x = .x$track_time_simple,
        y = .x$latitude,
        new_x = .y
      )),
      interp_lon = purrr::map2(data, interp_time, ~ interpolate_spline(
        x = .x$track_time_simple,
        y = unwrap_lon(.x$longitude),
        new_x = .y
      ))
    ) |>
    select(-data) |>
    tidyr::unnest(interp_time:interp_lon) |>
    ungroup() |>
    mutate(date = start_time + minutes(60 * interp_time)) |>
    select(
      unique_identifier, storm_id, usa_atcf_id, STORM_GENESIS_DATE_UTC, date,
      interp_lat:interp_lon
    ) |>
    rename(
      tclat = interp_lat,
      tclon = interp_lon
    )

  calc_closest_dist <- function(sid) {
    storm_tracks <- subset(hurr_tracks_interp, unique_identifier == sid)
    this_storm <- storm_tracks$storm_id[1]
    this_id <- storm_tracks$usa_atcf_id[1]
    this_genesis_date <- storm_tracks$STORM_GENESIS_DATE_UTC[1]

    # Calculate distance from county center to storm path (returns dist in km)
    # tclon is unwrapped (see the spline above); great-circle distance is
    # unaffected by the offset, but hand sp values inside [-180, 180) anyway.
    storm_lons <- wrap_lon(storm_tracks$tclon)
    storm_county_distances <- spDists(
      as.matrix(adm2_points[, c("glon", "glat")]),
      cbind(storm_lons, storm_tracks$tclat),
      longlat = TRUE
    )

    min_locs <- apply(storm_county_distances, 1, which.min)
    min_dists <- apply(storm_county_distances, 1, min)

    closest_dist <- adm2_points |>
      mutate(
        closest_date = storm_tracks$date[min_locs],
        storm_lat = storm_tracks$tclat[min_locs],
        storm_long = storm_lons[min_locs],
        storm_dist = min_dists,
        storm_id = this_storm,
        usa_atcf_id = this_id,
        STORM_GENESIS_DATE_UTC = this_genesis_date,
        unique_identifier = sid
      ) |>
      select(
        gridid, storm_id, usa_atcf_id,
        STORM_GENESIS_DATE_UTC, unique_identifier, closest_date, storm_dist
      ) |>
      rename(adm2_id = gridid)

    closest_dist
  }

  log_info("  * Calculating closest dist each hurricane is to each district...")
  if (num_workers > 1L) {
    plan(multisession, workers = num_workers)
    log_info("  * using {num_workers} workers (multisession)")
  } else {
    plan(sequential)
    log_info("  * using 1 worker (sequential)")
  }
  hurrs <- as.character(unique(hurr_tracks_interp$unique_identifier))
  closest_dist <- hurrs |>
    future_map(
      calc_closest_dist,
      .options = furrr_options(seed = TRUE),
      .progress = FALSE
    ) |>
    purrr::list_rbind()
  plan(sequential)

  log_info("  * Calculating storms_to_be_included...")
  storms_to_be_included <- closest_dist |>
    fgroup_by(adm2_id, unique_identifier) |>
    fsummarise(min_storm_dist = fmin(storm_dist)) |>
    fsubset(
      min_storm_dist <= max_storm_dist_km,
      select = c("unique_identifier", "adm2_id")
    )
  colnames(storms_to_be_included) <- c("unique_identifier", "adm2_id")

  log_info("  * Joining storms_to_be_included and closest_dist...")
  closest_dist_df <- storms_to_be_included |>
    left_join(closest_dist, by = c("unique_identifier", "adm2_id"))

  included_storms <- unique(closest_dist_df$unique_identifier)

  log_info("  * Writing raw evaluated storm tracks for {year}...")
  storm_tracks_output <- hurr_tracks_sub |>
    filter(unique_identifier %in% included_storms) |>
    arrange(unique_identifier, ISO_TIME) |>
    transmute(
      STORM_ID = unique_identifier,
      ISO_TIME = ISO_TIME,
      LAT = latitude,
      LON = wrap_lon(longitude),
      USA_WIND = wind,
      USA_PRES = USA_PRES,
      USA_STATUS = USA_STATUS,
      USA_RMW = USA_RMW,
      BASIN = BASIN,
      SEASON = SEASON
    )

  arrow::write_parquet(
    storm_tracks_output,
    here(storm_tracks_dir, paste0(year, ".parquet")),
    compression = "gzip"
  )

  log_info("  * Applying stormwindmodel to calc wind info...")
  if (num_workers > 1L) {
    plan(multisession, workers = num_workers)
    log_info("  * using {num_workers} workers (multisession)")
  } else {
    plan(sequential)
    log_info("  * using 1 worker (sequential)")
  }
  # apply stormwindmodel to calculate wind info
  storms <- unique(closest_dist_df$unique_identifier)
  storm_id_table <- closest_dist_df |>
    select(storm_id, usa_atcf_id, unique_identifier, STORM_GENESIS_DATE_UTC) |>
    distinct()

  adm2_points$glandsea <- TRUE

  calc_storm_winds <- function(sid) {
    storm_track <- subset(hurr_tracks_sub, unique_identifier == sid) |>
      select(date, latitude, longitude, wind)

    storm_id <- storm_id_table$storm_id[storm_id_table$unique_identifier == sid]
    usa_atcf_id <- storm_id_table$usa_atcf_id[
      storm_id_table$unique_identifier == sid
    ]
    storm_genesis_date_utc <- storm_id_table$STORM_GENESIS_DATE_UTC[
      storm_id_table$unique_identifier == sid
    ]

    get_grid_winds(
      hurr_track = storm_track,
      grid_df = adm2_points
    ) |>
      rename(adm2_id = gridid) |>
      mutate(
        sid = sid,
        storm_id = storm_id,
        usa_atcf_id = usa_atcf_id,
        STORM_GENESIS_DATE_UTC = storm_genesis_date_utc
      )
  }

  storm_winds <- storms |>
    future_map(
      calc_storm_winds,
      .options = furrr_options(seed = TRUE),
      .progress = FALSE
    )

  plan(sequential)

  log_info("  * Joining storm_winds and closes_dist...")
  storm_winds_dat <- data.table::rbindlist(storm_winds) |>
    left_join(
      closest_dist |> select(-storm_id, -usa_atcf_id, -STORM_GENESIS_DATE_UTC),
      by = c("adm2_id", "sid" = "unique_identifier")
    )

  output_df <- storm_winds_dat |>
    transmute(
      ADM2_ID = adm2_id,
      STORM_ID = sid,
      DATETIME_STORM_CLOSEST = closest_date,
      DATETIME_MAX_WIND = date_time_max_wind,
      STORM_DIST_KM = storm_dist,
      VMAX_SUST_MS = vmax_sust,
      SUST_DUR_MINUTES = sust_dur,
      VMAX_GUST_MS = vmax_gust,
      GUST_DUR_MINUTES = gust_dur,
      STORM_NAME = storm_id,
      USA_ATCF_ID = usa_atcf_id,
      STORM_GENESIS_DATE_UTC = STORM_GENESIS_DATE_UTC
    )

  log_info("  * Writing {year}.parquet...")
  arrow::write_parquet(
    output_df,
    here(output_dir, paste0(year, ".parquet")),
    compression = "gzip"
  )
}

# Build & filter jobs ----------------------------------------------------------
already_done <- vapply(centroid_files, function(f) {
  file.exists(here(output_dir, paste0(get_year_from_path(f), ".parquet")))
}, logical(1))
pending_files <- centroid_files[!already_done]

log_info(
  "{sum(already_done)}/{length(centroid_files)} output files already exist"
)
log_info("{length(pending_files)} files to generate")

# Run with progress bar --------------------------------------------------------
purrr::walk(pending_files, gen_track_data)
log_info("wind exposure data generation complete.")
