# b_gen_wind_radii_data.R
# =============================================================================
# Generate wind-radii-based wind exposure data, globally, from IBTrACS.
#
# Global generalization of 07-process_wr_tracks.R in hurricaneexposuredata
# (HURDAT2 + US counties)
#
# The original find_storm_wind.c is NOT an interpolation; per the
# hurricaneexposuredata docs it is a banded step function:
#   * peak wind takes only {0, 34, 50, 64} kt, by which wind-radius ring the
#     point falls inside (in its geographic quadrant);
#   * duration = minutes with sustained wind >= 34 kt
#     (time inside the r34 ring).
#
# Algorithm, per storm, per 15-min step, per candidate ADM2 centroid:
#   1. great-circle distance + initial bearing -> quadrant
#      (NE [0,90), SE [90,180), SW [180,270), NW [270,360));
#   2. pick that quadrant's r34/r50/r64 (nautical miles);
#   3. band = 64 if d<=r64 else 50 if d<=r50 else 34 if d<=r34 else 0;
#   4. peak_wind = max band over time; dur = (#steps with d<=r34) * 15 min.
# Both distance and bearing use sin/cos/atan2 of the longitude difference, so
# this is dateline-safe; quadrants are geographic, so it is hemisphere-safe.
#
# Units: IBTrACS USA_R* radii are nautical miles, USA_WIND knots (no conversion
# needed; radii compared against distance converted to nmi). Vmax is unused.
#
# Data-quality caveat: IBTrACS wind radii are far sparser than position
# (mainly US-agency basins, largely >= 2004). Storms with no radii at all are
# skipped; partial gaps are linearly interpolated and missing -> zero extent.
# Treat this dataset as COMPLEMENTARY to 04 (parametric, works everywhere).
# =============================================================================

# Package imports --------------------------------------------------------------
suppressPackageStartupMessages({
  library(argparse)
  library(dplyr)
  library(furrr)
  library(here)
  library(stats)
  library(future)
  library(lubridate)
  library(purrr)
  library(readr)
  library(tibble)
  library(tidyr)
})
source(here("src", "helpers", "utils.R"))
source(here("src", "helpers", "wind", "ibtracs_io.R"))
init_logging("2b")

# Argument parsing -------------------------------------------------------------
parser <- ArgumentParser(
  description = "Generate global wind-radii wind exposure data from IBTrACS."
)
parser$add_argument(
  "--max_storm_dist_km",
  type = "integer",
  default = 2000L,
  metavar = "N",
  help = paste(
    "Safety cap (km) on the bounding-box prefilter radius. The prefilter is",
    "normally sized from each storm's own largest reported wind radius, which",
    "makes it lossless, so this only binds against implausible input. The",
    "largest r34 in IBTrACS is 780 nmile (~1445 km). Default: 2000."
  )
)
parser$add_argument(
  "--num_workers",
  type = "integer",
  default = parallelly::availableCores() %/% 2L,
  metavar = "N",
  help = paste(
    "Number of parallel workers for processing storms within a year.",
    "1 runs sequentially. Values > 1 use a multisession plan.",
    "Automatically capped at floor(availableCores() / 2)."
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
output_dir <- here(int_dir, "02_wind", "b_wind_radii_data")
dir.create(output_dir, recursive = TRUE, showWarnings = FALSE)

# Constants --------------------------------------------------------------------
r_earth_km <- 6371.0088
km_per_nmile <- 1.852
deg2rad <- pi / 180
step_min <- 15L # interpolation step (0.25 h)
# RADII_ADJ in hurricaneexposuredata's find_storm_wind.c. A reported wind
# radius is the MAXIMUM extent of that wind speed in its quadrant, so using it
# raw overstates the area actually experiencing the wind; the source method
# shrinks every radius to 85% before testing containment. Kept identical here
# so this dataset stays comparable to hurricaneexposuredata.
radii_adj <- 0.85

# Wind-radii column names ------------------------------------------------------
wr_cols <- c(
  "USA_R34_NE", "USA_R34_SE", "USA_R34_SW", "USA_R34_NW",
  "USA_R50_NE", "USA_R50_SE", "USA_R50_SW", "USA_R50_NW",
  "USA_R64_NE", "USA_R64_SE", "USA_R64_SW", "USA_R64_NW"
)
wr_cols_tidy <- tolower(wr_cols) # usa_r34_ne ...

# Load IBTrACS (with wind radii) ----------------------------------------------
log_info("Reading IBTrACS data (with wind radii)...")
ibtracs_path <- here(raw_dir, "ibtracs.since1980.list.v04r01.csv")
ibtracs_col_names <- read_ibtracs_column_names(ibtracs_path)

wr_coltypes <- rep(list(col_double()), length(wr_cols))
names(wr_coltypes) <- wr_cols

ibtracs_df <- read_ibtracs(
  ibtracs_path,
  col_names = ibtracs_col_names,
  col_types = do.call(cols, c(
    list(
      USA_LAT = col_double(), USA_LON = col_double(), USA_WIND = col_double()
    ),
    wr_coltypes
  ))
) |>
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
    unique_identifier = SID,
    usa_atcf_id = USA_ATCF_ID,
    wind = USA_WIND
  ) |>
  rename_with(tolower, all_of(wr_cols)) |>
  select(
    unique_identifier, storm_id, usa_atcf_id, start_year, date,
    latitude, longitude, wind, STORM_GENESIS_DATE_UTC, all_of(wr_cols_tidy)
  ) |>
  drop_na(
    latitude, longitude, wind, usa_atcf_id
  ) # position essential; radii may be NA

# Population centroids ---------------------------------------------------------
centroid_dir <- here(int_dir, "01_pop", "c_pop_centroids")
centroid_files <- sort(list.files(
  centroid_dir,
  pattern = "\\.parquet$", full.names = TRUE
))

# Empty-output helper (stable schema for years with no exposure) ---------------
empty_output <- function() {
  tibble(
    ADM2_ID = character(), STORM_ID = character(),
    DATETIME_STORM_CLOSEST = as.POSIXct(character()),
    STORM_DIST_KM = double(),
    WIND_RADII_VMAX_SUST_MS = double(),
    WIND_RADII_SUST_DUR_MINUTES = double(),
    STORM_NAME = character(), USA_ATCF_ID = character(),
    STORM_GENESIS_DATE_UTC = as.Date(character())
  )
}

# Per-year driver -------------------------------------------------------------
gen_wr_track_data <- function(centroid_file) {
  year <- get_year_from_path(centroid_file)
  log_info("Generating wind-radii track data for {year}...")

  adm2_points <- arrow::read_parquet(centroid_file) |>
    rename(
      gridid = ADM2_ID,
      glat = POP_CENTROID_LAT,
      glon = POP_CENTROID_LON
    ) |>
    select(gridid, glat, glon)

  write_empty <- function() {
    arrow::write_parquet(
      empty_output(), here(output_dir, paste0(year, ".parquet")),
      compression = "gzip"
    )
    invisible(NULL)
  }

  log_info("  * Filtering storms (>= 2 obs, >=1 wind radius for {year})...")
  storms_year <- ibtracs_df |>
    filter(start_year == year) |>
    group_by(unique_identifier) |>
    filter(n() >= 2) |>
    ungroup()

  if (nrow(storms_year) == 0) {
    log_info("  * No storms with >=2 obs for {year}.")
    return(write_empty())
  }

  # Drop storms with no wind radii at all (metric undefined for them).
  pre_count <- storms_year |>
    pull(unique_identifier) |>
    unique() |>
    length()
  radii_present <- rowSums(!is.na(as.matrix(storms_year[wr_cols_tidy]))) > 0
  storms_year$.has_radius <- radii_present
  keep_ids <- storms_year |>
    group_by(unique_identifier) |>
    summarise(keep = any(.has_radius), .groups = "drop") |>
    filter(keep) |>
    pull(unique_identifier)
  storms_year <- storms_year |>
    filter(unique_identifier %in% keep_ids) |>
    select(-.has_radius)

  post_count <- length(keep_ids)
  dropped_count <- pre_count - post_count
  if (dropped_count > 0) {
    log_warn(paste(
      "  * Skipping {dropped_count} storm(s)",
      "w/o reported wind radii for {year}."
    ))
  }

  if (nrow(storms_year) == 0) {
    log_info("  * No storms remaining after storm-drop filter for {year}.")
    return(write_empty())
  }

  log_info("  * Interpolating tracks and wind radii to 15min intervals...")
  tracks_interp <- storms_year |>
    mutate(date_time = ymd_hm(date)) |>
    # unwrap_lon() below and first(date_time) both depend on row order, so make
    # the chronological ordering explicit rather than inheriting IBTrACS's.
    arrange(unique_identifier, date_time) |>
    group_by(unique_identifier) |>
    mutate(
      start_time = first(date_time),
      track_time_simple = as.numeric(
        difftime(date_time, first(date_time), units = "hours")
      )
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
      # lat/lon: natural cubic splines. Longitude is unwrapped first: raw
      # IBTrACS longitudes jump 179.9 -> -179.8 at the antimeridian, and a
      # spline through that discontinuity sweeps across the whole globe. The
      # result stays unwrapped so the bbox prefilter below can use a plain
      # min/max span; distance and bearing are computed on wrapped values.
      interp_lat = purrr::map2(
        data, interp_time, ~ stormwindmodel::interpolate_spline(
          x = .x$track_time_simple, y = .x$latitude, new_x = .y
        )
      ),
      interp_lon = purrr::map2(
        data, interp_time, ~ stormwindmodel::interpolate_spline(
          x = .x$track_time_simple, y = unwrap_lon(.x$longitude), new_x = .y
        )
      ),
      # radii: linear, ends clamped (rule = 2).
      #
      # A blank USA_R* in IBTrACS is NOT a missing measurement -- it is an
      # explicit zero, meaning the wind field does not reach into that quadrant.
      # Verified against HURDAT2 on the Atlantic 2004+ overlap: of 10,388
      # quadrant readings blank in IBTrACS, 10,388 (100%) are exactly 0 in
      # HURDAT2, and all 27,168 readings present in both are identical.
      #
      # So the zero substitution has to happen BEFORE interpolating. Treating
      # blank as NA and letting approx() drop it bridges between the surrounding
      # non-zero observations, inventing extent that was measured to be absent:
      # it made our radii larger than hurricaneexposuredata's in 15.5% of
      # interpolated values and smaller in 0.0%, biasing bands upward.
      interp_radii = purrr::map2(data, interp_time, function(d, nt) {
        tibble::as_tibble(stats::setNames(
          lapply(wr_cols_tidy, function(col) {
            y <- tidyr::replace_na(d[[col]], 0)
            if (length(y) < 2) {
              rep(0, length(nt))
            } else {
              approx(x = d$track_time_simple, y = y, xout = nt, rule = 2)$y
            }
          }),
          paste0("interp_", wr_cols_tidy)
        ))
      })
    ) |>
    select(-data) |>
    tidyr::unnest(c(interp_time, interp_lat, interp_lon, interp_radii)) |>
    ungroup() |>
    mutate(
      date = start_time + lubridate::dminutes(60 * interp_time),
      across(dplyr::starts_with("interp_usa_r"), ~ tidyr::replace_na(.x, 0))
    ) |>
    select(
      unique_identifier, storm_id, usa_atcf_id, date,
      STORM_GENESIS_DATE_UTC, interp_lon, interp_lat,
      dplyr::starts_with("interp_usa_r")
    )

  # Per-storm: bbox prefilter, then vectorized banding over 15-min steps -------
  calc_storm_wr_winds <- function(sid) {
    st <- tracks_interp[tracks_interp$unique_identifier == sid, ]
    this_storm <- st$storm_id[1]
    this_id <- st$usa_atcf_id[1]
    this_genesis_date <- st$STORM_GENESIS_DATE_UTC[1]

    slon <- st$interp_lon # continuous (unwrapped); may exit [-180, 180)
    slon_w <- wrap_lon(slon) # wrapped, for distance and bearing
    slat <- st$interp_lat
    n_steps <- length(slon)

    # --- cheap bounding-box prefilter (superset; banding filters the rest) ---
    # Sized from THIS storm rather than a constant. The prefilter's only job is
    # to skip ADM2s that cannot be inside any wind ring, and the outermost ring
    # is always r34, so an ADM2 farther than the largest (adjusted) r34 from
    # every track point is provably outside every ring -- nothing can be lost.
    #
    # The previous fixed 500 km was below the observed range: r34 reaches 1445
    # km and its 99th percentile is 556 km, so for the ~7.5% of storms whose
    # wind field exceeds 500 km it discarded ADM2s that were genuinely inside
    # the 34-kt ring (Sandy 2012 lost 12 districts covering ~2.5M people).
    # Median r34 is ~157 km, so most storms now get a SMALLER box than before.
    r34_cols <- c(
      "interp_usa_r34_ne", "interp_usa_r34_se",
      "interp_usa_r34_sw", "interp_usa_r34_nw"
    )
    reach_km <- max(as.matrix(st[, r34_cols]), na.rm = TRUE) *
      radii_adj * km_per_nmile
    # 5% margin absorbs the flat 111 km/degree conversion below; the cap only
    # guards against implausible input.
    reach_km <- min(max(reach_km, 1) * 1.05, max_storm_dist_km)
    deg_buf <- reach_km / 111 # ~km per degree latitude
    lat_lo <- min(slat) - deg_buf
    lat_hi <- max(slat) + deg_buf
    cand <- adm2_points[
      adm2_points$glat >= lat_lo & adm2_points$glat <= lat_hi,
    ]
    # Longitude box, widened by 1/cos(lat) so it stays a safe superset at
    # higher latitudes. slon is unwrapped, so a track crossing the antimeridian
    # spans e.g. 175..185 instead of a spurious ~360 -- this no longer degrades
    # to "keep the entire latitude band" for those storms. Candidates are
    # shifted into the track's 360-degree branch before comparing. The span
    # guard still skips the (nonexistent) track that circles the globe.
    if ((max(slon) - min(slon)) < 180) {
      cosf <- max(cos(max(abs(slat)) * deg2rad), 0.1)
      lon_buf <- deg_buf / cosf
      lon_lo <- min(slon) - lon_buf
      lon_hi <- max(slon) + lon_buf
      lon_mid <- (lon_lo + lon_hi) / 2
      glon_shifted <- cand$glon + 360 * round((lon_mid - cand$glon) / 360)
      cand <- cand[glon_shifted >= lon_lo & glon_shifted <= lon_hi, ] # nolint
    }
    if (nrow(cand) == 0) {
      return(NULL)
    }

    m <- nrow(cand)
    dmat_km <- sp::spDists(
      as.matrix(cand[, c("glon", "glat")]),
      cbind(slon_w, slat),
      longlat = TRUE
    )
    glat_r <- cand$glat * deg2rad
    glon_r <- cand$glon * deg2rad
    sin_glat <- sin(glat_r)
    cos_glat <- cos(glat_r)

    # Quadrant radii vectors over time (nautical miles), each scaled by
    # radii_adj exactly as find_storm_wind.c does. Applied here, at the single
    # point of extraction, so every downstream use inherits it -- r34 is read
    # twice below (band assignment and the >=34 kt duration count) and both
    # must use the same adjusted value.
    r34_ne <- st$interp_usa_r34_ne * radii_adj
    r34_se <- st$interp_usa_r34_se * radii_adj
    r34_sw <- st$interp_usa_r34_sw * radii_adj
    r34_nw <- st$interp_usa_r34_nw * radii_adj
    r50_ne <- st$interp_usa_r50_ne * radii_adj
    r50_se <- st$interp_usa_r50_se * radii_adj
    r50_sw <- st$interp_usa_r50_sw * radii_adj
    r50_nw <- st$interp_usa_r50_nw * radii_adj
    r64_ne <- st$interp_usa_r64_ne * radii_adj
    r64_se <- st$interp_usa_r64_se * radii_adj
    r64_sw <- st$interp_usa_r64_sw * radii_adj
    r64_nw <- st$interp_usa_r64_nw * radii_adj

    peak <- numeric(m) # peak band, kt
    dur_steps <- integer(m) # steps with sustained wind >= 34 kt
    min_d <- rep(Inf, m) # closest distance, km
    min_t <- rep(NA_integer_, m) # step index of closest approach

    for (t in seq_len(n_steps)) {
      slat_t <- slat[t] * deg2rad
      slon_t <- slon_w[t] * deg2rad
      dlat <- glat_r - slat_t
      dlon <- glon_r - slon_t

      d_km <- dmat_km[, t]
      d_nmi <- d_km / km_per_nmile

      # initial bearing storm -> centroid, degrees [0, 360)
      y <- sin(dlon) * cos_glat
      x <- cos(slat_t) * sin_glat - sin(slat_t) * cos_glat * cos(dlon)
      brg <- (atan2(y, x) / deg2rad) %% 360
      quad <- findInterval(brg, c(0, 90, 180, 270)) # 1 NE,2 SE,3 SW,4 NW

      r34 <- ifelse(
        quad == 1L, r34_ne[t],
        ifelse(quad == 2L, r34_se[t], ifelse(quad == 3L, r34_sw[t], r34_nw[t]))
      )
      r50 <- ifelse(
        quad == 1L, r50_ne[t],
        ifelse(quad == 2L, r50_se[t], ifelse(quad == 3L, r50_sw[t], r50_nw[t]))
      )
      r64 <- ifelse(
        quad == 1L, r64_ne[t],
        ifelse(quad == 2L, r64_se[t], ifelse(quad == 3L, r64_sw[t], r64_nw[t]))
      )

      band <- ifelse(
        d_nmi <= r64, 64,
        ifelse(d_nmi <= r50, 50, ifelse(d_nmi <= r34, 34, 0))
      )

      peak <- pmax(peak, band)
      dur_steps <- dur_steps + (d_nmi <= r34)
      closer <- d_km < min_d
      min_d[closer] <- d_km[closer]
      min_t[closer] <- t
    }

    keep <- peak > 0 # only ADM2s that were actually inside a wind ring
    if (!any(keep)) {
      return(NULL)
    }

    data.frame(
      ADM2_ID = cand$gridid[keep],
      WIND_RADII_VMAX_SUST_MS = peak[keep] * 0.5144, # kt to m/s
      WIND_RADII_SUST_DUR_MINUTES = dur_steps[keep] * step_min, # mins >= 34 kt
      STORM_DIST_KM = min_d[keep], # km, closest approach
      DATETIME_STORM_CLOSEST = st$date[min_t[keep]],
      STORM_NAME = this_storm,
      USA_ATCF_ID = this_id,
      STORM_ID = sid,
      STORM_GENESIS_DATE_UTC = this_genesis_date,
      stringsAsFactors = FALSE
    )
  }
  log_info("  * Computing wind-radii bands per storm...")
  if (num_workers > 1L) {
    plan(multisession, workers = num_workers)
    log_info("  * using {num_workers} workers (multisession)")
  } else {
    plan(sequential)
    log_info("  * using 1 worker (sequential)")
  }

  storms <- as.character(unique(tracks_interp$unique_identifier))
  winds_parallel <- storms |>
    future_map(
      calc_storm_wr_winds,
      .options = furrr_options(
        seed = TRUE, packages = c("stats", "dplyr", "purrr")
      ),
      .progress = FALSE
    )
  if (all(sapply(winds_parallel, is.null))) {
    plan(sequential)
    log_info("  * No exposed ADM2 x storm rows for {year}.")
    return(write_empty())
  }
  winds_year <- purrr::list_rbind(winds_parallel)
  plan(sequential)

  if (is.null(winds_year) || nrow(winds_year) == 0) {
    log_info("  * No exposed ADM2 x storm rows for {year}.")
    return(write_empty())
  }

  winds_year <- winds_year |>
    select(
      ADM2_ID, STORM_ID, DATETIME_STORM_CLOSEST, STORM_DIST_KM,
      WIND_RADII_VMAX_SUST_MS, WIND_RADII_SUST_DUR_MINUTES, STORM_NAME,
      USA_ATCF_ID, STORM_GENESIS_DATE_UTC
    )

  log_info("  * Writing {year}.parquet ({nrow(winds_year)} rows)...")
  arrow::write_parquet(
    winds_year, here(output_dir, paste0(year, ".parquet")),
    compression = "gzip"
  )
  invisible(NULL)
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

# Run (years sequential; storms within a year parallel) ------------------------
purrr::walk(pending_files, gen_wr_track_data)
log_info("wind-radii wind exposure generation complete.")
