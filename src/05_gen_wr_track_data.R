# 07_gen_wr_track_data.R
# =============================================================================
# Generate wind-radii-based wind exposure data, globally, from IBTrACS.
#
# Global generalization of 07-process_wr_tracks.R (HURDAT2 + US counties),
# mirroring 04_gen_best_track_data.R's structure (argparse / furrr / per-year
# parquet). PURE R -- no C, no .so, no compilation.
#
# The original find_storm_wind.c is NOT an interpolation; per the
# hurricaneexposuredata docs it is a banded step function:
#   * peak wind takes only {0, 34, 50, 64} kt, by which wind-radius ring the
#     point falls inside (in its geographic quadrant);
#   * duration = minutes with sustained wind >= 34 kt
#     (time inside the r34 ring).
# That reproduces here in a few vectorized lines, so the C dependency is gone.
#
# Algorithm, per storm, per 15-min step, per candidate ADM2 centroid:
#   1. great-circle distance (haversine) + initial bearing -> quadrant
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
  library(sf)
  library(future)
  library(lubridate)
  library(purrr)
  library(readr)
  library(tibble)
  library(tidyr)
})
source(here("src", "utils.R"))
init_logging("05")

# Argument parsing -------------------------------------------------------------
parser <- ArgumentParser(
  description = "Generate global wind-radii wind exposure data from IBTrACS."
)
parser$add_argument(
  "--max_storm_dist_km",
  type = "integer",
  default = 500L,
  metavar = "N",
  help = paste(
    "Bounding-box prefilter radius (km): only ADM2 centroids within roughly",
    "this distance of a storm track are evaluated. Compute bound only -- the",
    "banding returns 0 beyond the reported radii anyway. Keep it ABOVE the max",
    "34-kt extent (~250 nmile ~= 463 km). Default: 500."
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
output_dir <- here(final_dir, "05_wr_wind_exposure_data")
dir.create(output_dir, recursive = TRUE, showWarnings = FALSE)

# Constants --------------------------------------------------------------------
r_earth_km <- 6371.0088
km_per_nmile <- 1.852
deg2rad <- pi / 180
step_min <- 15L # interpolation step (0.25 h)

# Wind-radii column names ------------------------------------------------------
wr_cols <- c(
  "USA_R34_NE", "USA_R34_SE", "USA_R34_SW", "USA_R34_NW",
  "USA_R50_NE", "USA_R50_SE", "USA_R50_SW", "USA_R50_NW",
  "USA_R64_NE", "USA_R64_SE", "USA_R64_SW", "USA_R64_NW"
)
wr_cols_tidy <- tolower(wr_cols) # usa_r34_ne ...

# Natural cubic spline (replaces stormwindmodel::interpolate_spline; base R) ---
natural_spline <- function(x, y, xout) {
  stats::splinefun(x = x, y = y, method = "natural")(xout)
}

# Load IBTrACS (with wind radii) ----------------------------------------------
log_info("Reading IBTrACS data (with wind radii)...")
ibtracs_path <- here(raw_dir, "ibtracs.since1980.list.v04r01.csv")
ibtracs_col_names <- read_csv(
  ibtracs_path,
  n_max = 0, show_col_types = FALSE
) |> names()

wr_coltypes <- rep(list(col_double()), length(wr_cols))
names(wr_coltypes) <- wr_cols

ibtracs_df <- read_csv(
  ibtracs_path,
  skip = 2,
  col_names = ibtracs_col_names,
  col_types = do.call(cols, c(
    list(USA_LAT = col_double(), USA_LON = col_double()),
    wr_coltypes
  ))
) |>
  mutate(
    storm_id = paste0(
      tools::toTitleCase(tolower(NAME)), "-", substr(ISO_TIME, 1, 4)
    ),
    date = format(ISO_TIME, "%Y%m%d%H%M")
  ) |>
  rename(
    latitude = USA_LAT,
    longitude = USA_LON,
    unique_identifier = SID,
    usa_atcf_id = USA_ATCF_ID
  ) |>
  rename_with(tolower, all_of(wr_cols)) |>
  select(
    unique_identifier, storm_id, usa_atcf_id, date,
    latitude, longitude, all_of(wr_cols_tidy)
  ) |>
  drop_na(latitude, longitude) # position essential; radii may be NA

# Region / ADM2 key (identical to script 04) ----------------------------------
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
  left_join(who_key, by = c("Code")) |>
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

centroid_dir <- here(int_dir, "03_pop_centroids")
centroid_files <- sort(list.files(
  centroid_dir,
  pattern = "\\.csv$", full.names = TRUE
))

# Empty-output helper (stable schema for years with no exposure) ---------------
empty_output <- function() {
  tibble(
    adm2_id = character(), shapeName = character(), Code = character(),
    Entity = character(), who_region = character(),
    storm_id = character(), usa_atcf_id = character(),
    unique_identifier = character(),
    closest_date = as.POSIXct(character()),
    storm_dist = double(), vmax_sust = double(),
    vmax_gust = double(), sust_dur = double()
  )
}

# Per-year driver -------------------------------------------------------------
gen_wr_track_data <- function(centroid_file) {
  year <- get_year_from_path(centroid_file)
  log_info("Generating wind-radii track data for {year}...")

  adm2_points <- read_csv(centroid_file, show_col_types = FALSE) |>
    rename(gridid = shapeID, glat = weighted_y, glon = weighted_x) |>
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
    filter(as.numeric(substr(date, 1, 4)) == year) |>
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
    distinct(unique_identifier, date_time, .keep_all = TRUE) |>
    arrange(unique_identifier, date_time) |>
    group_by(unique_identifier) |>
    mutate(
      start_time = first(date_time),
      track_time_simple = as.numeric(
        difftime(date_time, first(date_time), units = "hours")
      )
    ) |>
    ungroup() |>
    group_by(unique_identifier, storm_id, usa_atcf_id, start_time) |>
    tidyr::nest() |>
    mutate(
      interp_time = purrr::map(data, ~ seq(
        from = first(.x$track_time_simple),
        to = last(.x$track_time_simple),
        by = 0.25
      )),
      # lat/lon: natural cubic splines
      interp_lat = purrr::map2(data, interp_time, ~ natural_spline(
        x = .x$track_time_simple, y = .x$latitude, xout = .y
      )),
      interp_lon = purrr::map2(data, interp_time, ~ natural_spline(
        x = .x$track_time_simple, y = .x$longitude, xout = .y
      )),
      # radii: linear; all-NA quadrant -> 0; ends clamped (rule = 2)
      interp_radii = purrr::map2(data, interp_time, function(d, nt) {
        tibble::as_tibble(stats::setNames(
          lapply(wr_cols_tidy, function(col) {
            y <- d[[col]]
            non_na_count <- sum(!is.na(y))
            if (non_na_count < 2) {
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
      interp_lon, interp_lat, dplyr::starts_with("interp_usa_r")
    )

  # Per-storm: bbox prefilter, then vectorized banding over 15-min steps -------
  calc_storm_wr_winds <- function(sid) {
    st <- tracks_interp[tracks_interp$unique_identifier == sid, ]
    this_storm <- st$storm_id[1]
    this_id <- st$usa_atcf_id[1]

    slon <- st$interp_lon
    slat <- st$interp_lat
    n_steps <- length(slon)

    # --- cheap bounding-box prefilter (superset; banding filters the rest) ---
    deg_buf <- max_storm_dist_km / 111 # ~km per degree latitude
    lat_lo <- min(slat) - deg_buf
    lat_hi <- max(slat) + deg_buf
    cand <- adm2_points[
      adm2_points$glat >= lat_lo & adm2_points$glat <= lat_hi,
    ]
    # longitude box only when the track doesn't span the dateline; widen by
    # 1/cos(lat) so it stays a safe superset at higher latitudes.
    if ((max(slon) - min(slon)) < 180) {
      cosf <- max(cos(max(abs(slat)) * deg2rad), 0.1)
      lon_buf <- deg_buf / cosf
      cand <- cand[cand$glon >= (min(slon) - lon_buf) & # nolint
        cand$glon <= (max(slon) + lon_buf), ] # nolint
    }
    if (nrow(cand) == 0) {
      return(NULL)
    }

    m <- nrow(cand)
    glat_r <- cand$glat * deg2rad
    glon_r <- cand$glon * deg2rad
    sin_glat <- sin(glat_r)
    cos_glat <- cos(glat_r)

    # quadrant radii vectors over time (nautical miles)
    r34_ne <- st$interp_usa_r34_ne
    r34_se <- st$interp_usa_r34_se
    r34_sw <- st$interp_usa_r34_sw
    r34_nw <- st$interp_usa_r34_nw
    r50_ne <- st$interp_usa_r50_ne
    r50_se <- st$interp_usa_r50_se
    r50_sw <- st$interp_usa_r50_sw
    r50_nw <- st$interp_usa_r50_nw
    r64_ne <- st$interp_usa_r64_ne
    r64_se <- st$interp_usa_r64_se
    r64_sw <- st$interp_usa_r64_sw
    r64_nw <- st$interp_usa_r64_nw

    peak <- numeric(m) # peak band, kt
    dur_steps <- integer(m) # steps with sustained wind >= 34 kt
    min_d <- rep(Inf, m) # closest distance, km
    min_t <- rep(NA_integer_, m) # step index of closest approach

    for (t in seq_len(n_steps)) {
      slat_t <- slat[t] * deg2rad
      slon_t <- slon[t] * deg2rad
      dlat <- glat_r - slat_t
      dlon <- glon_r - slon_t

      # haversine distance (km)
      a <- sin(dlat / 2)^2 + cos(slat_t) * cos_glat * sin(dlon / 2)^2
      d_km <- 2 * r_earth_km * asin(pmin(1, sqrt(a)))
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
      adm2_id = cand$gridid[keep],
      vmax_sust = peak[keep] * 0.5144, # kt to m/s
      vmax_gust = peak[keep] * 0.5144 * 1.49, # + gust factor
      sust_dur = dur_steps[keep] * step_min, # minutes >= 34 kt
      storm_dist = min_d[keep], # km, closest approach
      closest_date = st$date[min_t[keep]],
      storm_id = this_storm,
      usa_atcf_id = this_id,
      unique_identifier = sid,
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
    left_join(adm2_key, by = "adm2_id") |>
    select(
      adm2_id, shapeName, Code, Entity, who_region,
      storm_id, usa_atcf_id, unique_identifier,
      closest_date, storm_dist, vmax_sust, vmax_gust, sust_dur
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
