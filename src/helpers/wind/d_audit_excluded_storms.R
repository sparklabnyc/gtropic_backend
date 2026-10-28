# Package imports --------------------------------------------------------------
suppressPackageStartupMessages({
  library(arrow)
  library(dplyr)
  library(here)
  library(lubridate)
  library(readr)
  library(s2)
  library(sp)
})
source(here("src", "helpers", "utils.R"))
init_logging("2d")

# Constants --------------------------------------------------------------------
max_storm_dist_km <- 250
usa_fields <- c("USA_LAT", "USA_LON", "USA_WIND", "USA_ATCF_ID")
best_track_fields <- c("SID", "NAME", "SEASON", "ISO_TIME", usa_fields)
wind_radii_fields <- c(
  "USA_R34_NE", "USA_R34_SE", "USA_R34_SW", "USA_R34_NW",
  "USA_R50_NE", "USA_R50_SE", "USA_R50_SW", "USA_R50_NW",
  "USA_R64_NE", "USA_R64_SE", "USA_R64_SW", "USA_R64_NW"
)
wind_final_dir <- file.path(final_dir, "02_wind")

# Paths ------------------------------------------------------------------------
ibtracs_path <- here(raw_dir, "ibtracs.since1980.list.v04r01.csv")
centroid_dir <- here(int_dir, "01_pop", "c_pop_centroids")
storm_tracks_dir <- here(final_dir, "02_wind", "storm_tracks")
storm_metadata_dir <- here(final_dir, "02_wind", "storm_metadata")
output_dir <- here("data", "final_validation", "02_wind")
output_path <- here(output_dir, "excluded_storms.csv")
readme_path <- here(output_dir, "excluded_storms_README.md")

# Helpers ----------------------------------------------------------------------
collapse_or_na <- function(x, sep = "; ") {
  if (length(x) == 0L) {
    return(NA_character_)
  }
  paste(x, collapse = sep)
}

has_reason <- function(reasons, reason) {
  grepl(paste0("(^|; )", reason, "(; |$)"), reasons)
}

format_storage <- function(bytes) {
  if (bytes == 0) {
    return("0 B")
  }

  units <- c("B", "KiB", "MiB", "GiB", "TiB")
  unit_index <- min(floor(log(bytes, base = 1024)) + 1L, length(units))
  paste0(
    format(round(bytes / 1024^(unit_index - 1L), 1), trim = TRUE),
    " ",
    units[unit_index]
  )
}

wind_directory_size_bytes <- function() {
  du_output <- system2("du", c("-sk", wind_final_dir), stdout = TRUE)
  size_kib <- suppressWarnings(as.numeric(sub("\\s.*$", "", du_output[1])))
  if (length(size_kib) != 1L || is.na(size_kib)) {
    stop("Could not determine disk usage for ", wind_final_dir)
  }
  size_kib * 1024
}

read_published_storm_ids <- function(directory, columns) {
  files <- sort(list.files(
    directory,
    pattern = "\\.parquet$",
    full.names = TRUE
  ))
  if (length(files) == 0L) {
    return(character())
  }

  files |>
    lapply(function(path) {
      arrow::read_parquet(path, col_select = all_of(columns))
    }) |>
    lapply(function(df) as.character(df$STORM_ID)) |>
    unlist(use.names = FALSE) |>
    unique()
}

min_centroid_distances <- function(track_rows) {
  if (nrow(track_rows) == 0L) {
    return(tibble(
      STORM_ID = character(),
      MIN_STORM_TRACK_POINTS_DIST_TO_ANY_ADM2_POP_CENTROID_KM = double()
    ))
  }

  years <- sort(unique(track_rows$GENESIS_YEAR))
  outputs <- lapply(years, function(year) {
    year_tracks <- track_rows |>
      filter(GENESIS_YEAR == year)
    centroid_path <- here(centroid_dir, paste0(year, ".parquet"))

    if (!file.exists(centroid_path)) {
      stop("Missing ADM2 population-centroid file: ", centroid_path)
    }

    centroids <- arrow::read_parquet(
      centroid_path,
      col_select = c("POP_CENTROID_LON", "POP_CENTROID_LAT")
    )
    centroid_points <- s2_lnglat(
      centroids$POP_CENTROID_LON,
      centroids$POP_CENTROID_LAT
    )
    track_points <- s2_lnglat(year_tracks$USA_LON, year_tracks$USA_LAT)
    nearest_centroid <- s2_closest_feature(track_points, centroid_points)
    nearest_coords <- as.matrix(centroids[nearest_centroid, c(
      "POP_CENTROID_LON", "POP_CENTROID_LAT"
    )])
    # s2 efficiently identifies the nearest centroid. Match the best-track
    # generator's sp::spDists() distance calculation for the reported value and
    # its 250 km threshold decision.
    distances_km <- vapply(seq_len(nrow(year_tracks)), function(i) {
      spDistsN1(
        matrix(c(year_tracks$USA_LON[i], year_tracks$USA_LAT[i]), ncol = 2),
        nearest_coords[i, ],
        longlat = TRUE
      )
    }, numeric(1))

    tibble(
      STORM_ID = year_tracks$SID,
      distance_km = distances_km
    ) |>
      group_by(STORM_ID) |>
      summarise(
        MIN_STORM_TRACK_POINTS_DIST_TO_ANY_ADM2_POP_CENTROID_KM =
          min(distance_km),
        .groups = "drop"
      )
  })

  bind_rows(outputs)
}

write_readme <- function(audit,
                         all_storm_ids,
                         final_storm_ids,
                         best_track_storm_ids,
                         run_timestamp) {
  reason_names <- c(
    "MISSING_USA_FIELDS",
    "NUM_OBS",
    "MISSING_WIND_RADII_REQS",
    "MIN_STORM_TRACK_POINTS_DIST_TO_ANY_ADM2_POP_CENTROID_KM"
  )
  reason_counts <- vapply(
    reason_names,
    function(reason) {
      sum(has_reason(audit$EXCLUSION_REASONS, reason))
    },
    integer(1)
  )
  fully_excluded <- !audit$STORM_ID %in% final_storm_ids
  radii_only <- audit$EXCLUSION_REASONS == "MISSING_WIND_RADII_REQS"
  radii_only_retained <- sum(radii_only & !fully_excluded)
  radii_missing_retained <- sum(
    has_reason(audit$EXCLUSION_REASONS, "MISSING_WIND_RADII_REQS") &
      !fully_excluded
  )
  distance_retained <- sum(
    has_reason(
      audit$EXCLUSION_REASONS,
      "MIN_STORM_TRACK_POINTS_DIST_TO_ANY_ADM2_POP_CENTROID_KM"
    ) & !fully_excluded
  )

  distance_column <- "MIN_STORM_TRACK_POINTS_DIST_TO_ANY_ADM2_POP_CENTROID_KM"
  distance_audit <- audit |>
    filter(!is.na(.data[[distance_column]]))
  finite_thresholds <- seq(250, by = 100, length.out = 20)
  all_modelled_at <- which(vapply(finite_thresholds, function(threshold_km) {
    all(distance_audit[[distance_column]] <= threshold_km)
  }, logical(1)))[1]
  thresholds_km <- if (is.na(all_modelled_at)) {
    c(finite_thresholds, Inf)
  } else {
    finite_thresholds[seq_len(all_modelled_at)]
  }
  wind_directory_size <- wind_directory_size_bytes()
  storage_per_modelled_storm <- wind_directory_size /
    length(best_track_storm_ids)

  threshold_table <- lapply(thresholds_km, function(threshold_km) {
    within_threshold <- if (is.infinite(threshold_km)) {
      rep(TRUE, nrow(distance_audit))
    } else {
      distance_audit[[distance_column]] <= threshold_km
    }
    newly_modelled_storms <- sum(within_threshold)
    still_excluded_storms <- nrow(distance_audit) - newly_modelled_storms
    added_storage <- newly_modelled_storms * storage_per_modelled_storm

    list(
      threshold = if (is.infinite(threshold_km)) {
        "Inf"
      } else {
        as.character(threshold_km)
      },
      still_excluded_storms = still_excluded_storms,
      newly_modelled_storms = newly_modelled_storms,
      storage = format_storage(added_storage),
      storage_percent = paste0(
        format(
          round(100 * added_storage / wind_directory_size, 1),
          trim = TRUE
        ),
        "%"
      )
    )
  })
  threshold_lines <- vapply(threshold_table, function(row) {
    paste0(
      "| ", row$threshold, " km | ",
      format(row$still_excluded_storms, big.mark = ","), " | ",
      format(row$newly_modelled_storms, big.mark = ","), " | ~",
      row$storage, " | ", row$storage_percent, " |"
    )
  }, character(1))

  lines <- c(
    "# Wind exclusion audit",
    "",
    "## At a glance",
    "",
    paste0("- **Generated:** ", run_timestamp),
    paste0("- **Source script:** `src/helpers/wind/d_audit_excluded_storms.R`"),
    paste0("- **Raw IBTrACS storms examined:** ", length(all_storm_ids)),
    paste0(
      "- **Storms with at least one component-level exclusion:** ",
      nrow(audit)
    ),
    paste0(
      "- **Storms fully absent from final wind metadata:** ",
      sum(fully_excluded)
    ),
    paste0(
      "- **Retained storms missing only wind-radii data:** ",
      radii_only_retained
    ),
    paste0(
      "- **Retained storms with any missing-wind-radii finding:** ",
      radii_missing_retained
    ),
    paste0(
      "- **Retained through wind-radii despite best-track distance ",
      "exclusion:** ",
      distance_retained
    ),
    "",
    "## Exclusion-reason counts",
    "",
    "| Reason | Storms |",
    "| --- | ---: |",
    paste0("| `", reason_names, "` | ", reason_counts, " |"),
    "",
    "## Interpretation",
    "",
    "This is a **component-level audit**. A row means that at least one wind",
    "pipeline gate was not satisfied; it does not necessarily mean the",
    "storm is absent from the final wind products. In particular, a storm",
    "whose only reason",
    "is `MISSING_WIND_RADII_REQS` remains in the final data when it passed the",
    "best-track wind pipeline, but its wind-radii metrics are unavailable.",
    "",
    paste0(
      "The ", distance_retained, " storm(s) retained despite the distance ",
      "exclusion have wind-radii exposure rows, but no best-track/parametric",
      " wind rows. They account for the difference between the component-level",
      " audit total and the sum of fully excluded plus radii-only-retained ",
      "storms."
    ),
    "",
    paste0(
      "`MIN_STORM_TRACK_POINTS_DIST_TO_ANY_ADM2_POP_CENTROID_KM` uses the ",
      max_storm_dist_km,
      " km best-track inclusion threshold. It is the minimum great-circle",
      " distance between a valid storm track point and any population-weighted",
      " ADM2 centroid",
      " for the storm's genesis year."
    ),
    "",
    "A storm is counted as fully absent when its `STORM_ID` is not present",
    "in the local `data/final/02_wind/storm_metadata/*.parquet` files.",
    "This captures",
    "storms excluded from both the best-track and wind-radii contributions.",
    "",
    "## Effect of changing the best-track distance threshold",
    "",
    "This table is calculated from `excluded_storms.csv`; it does not repeat",
    "the spatial-distance analysis. It is limited to the",
    paste0(
      "**", nrow(distance_audit), " storms** with ",
      "`MIN_STORM_TRACK_POINTS_DIST_TO_ANY_ADM2_POP_CENTROID_KM`; other",
      " exclusion reasons are already respected by the audit and are outside",
      " this threshold-only comparison."
    ),
    "",
    "`Newly modeled storms` is the number of these distance-excluded storms",
    "admitted by the stated threshold. It includes storms already represented",
    "through wind-radii only: they would gain best-track model output, even",
    "though they would not become newly visible in final storm metadata.",
    "",
    "Estimated storage is the current allocated disk usage of",
    "`data/final/02_wind`, divided by the number of storms in local",
    "`storm_tracks` (the best-track-modeled storms), then multiplied by newly",
    "modeled storms. It is a coarse planning estimate: parquet compression and",
    "raw-track length vary by storm.",
    "",
    paste0(
      "**Current `data/final/02_wind` size:** ",
      format_storage(wind_directory_size), " (at ", run_timestamp, ").  ",
      "**Estimated storage per best-track-modeled storm:** ",
      format_storage(storage_per_modelled_storm), "."
    ),
    "",
    paste0(
      "| Threshold | Distance-threshold storms still excluded (of ",
      nrow(distance_audit), ") | Newly modeled storms | ",
      "Estimated added storage | Directory-size increase |"
    ),
    "| --- | ---: | ---: | ---: | ---: |",
    threshold_lines,
    "",
    "## CSV columns",
    "",
    "| Column | Meaning |",
    "| --- | --- |",
    "| `STORM_ID` | IBTrACS SID. |",
    paste0(
      "| `STORM_NAME` | Disambiguated `Name-YYYY` value used by ",
      "final wind files. |"
    ),
    paste0(
      "| `STORM_GENESIS_DATE_UTC` | Date of the first available ",
      "IBTrACS observation, or `NA`. |"
    ),
    "| `EXCLUSION_REASONS` | Semicolon-delimited applicable reason codes. |",
    paste0(
      "| `MIN_STORM_TRACK_POINTS_DIST_TO_ANY_ADM2_POP_CENTROID_KM` ",
      "| Minimum distance in km; populated only for the ",
      "distance-threshold reason. |"
    ),
    paste0(
      "| `MISSING_USA_FIELDS` | Semicolon-delimited required `USA_*` ",
      "fields absent for the entire storm. |"
    ),
    paste0(
      "| `NUM_OBS` | Number of observations valid for the best-track ",
      "pipeline; populated only for `NUM_OBS`. |"
    ),
    paste0(
      "| `MISSING_WIND_RADII_REQS` | `NO_USA_R34_R50_R64_VALUES` when ",
      "otherwise-valid wind-radii inputs have no reported radius. |"
    )
  )
  writeLines(lines, readme_path, useBytes = TRUE)
}

# Read and prepare IBTrACS -----------------------------------------------------
log_info("Reading IBTrACS data for exclusion audit...")
ibtracs_col_names <- read_csv(
  ibtracs_path,
  n_max = 0,
  show_col_types = FALSE
) |>
  names()

ibtracs <- read_csv(
  ibtracs_path,
  skip = 2,
  col_names = ibtracs_col_names,
  na = c("", " "),
  show_col_types = FALSE,
  col_types = cols(
    SID = col_character(),
    NAME = col_character(),
    SEASON = col_integer(),
    ISO_TIME = col_datetime(format = "%Y-%m-%d %H:%M:%S"),
    USA_LAT = col_double(),
    USA_LON = col_double(),
    USA_WIND = col_double(),
    USA_ATCF_ID = col_character(),
    .default = col_guess()
  )
) |>
  filter(!is.na(SID)) |>
  mutate(
    SID = trimws(SID),
    NAME = trimws(NAME),
    USA_ATCF_ID = trimws(USA_ATCF_ID),
    STORM_NAME = if_else(
      !is.na(NAME) & !is.na(SEASON),
      paste0(tools::toTitleCase(tolower(NAME)), "-", SEASON),
      NA_character_
    ),
    has_all_usa_fields = if_all(all_of(usa_fields), ~ !is.na(.x)),
    has_best_track_fields = if_all(all_of(best_track_fields), ~ !is.na(.x)),
    has_wind_radius = if_any(all_of(wind_radii_fields), ~ !is.na(.x))
  )

# Assess component gates -------------------------------------------------------
log_info("Assessing best-track and wind-radii eligibility by storm...")
audit <- ibtracs |>
  group_by(SID) |>
  summarise(
    STORM_NAME = first(STORM_NAME[!is.na(STORM_NAME)], default = NA_character_),
    STORM_GENESIS_DATE_UTC = if (all(is.na(ISO_TIME))) {
      as.Date(NA)
    } else {
      as.Date(min(ISO_TIME, na.rm = TRUE))
    },
    GENESIS_YEAR = year(STORM_GENESIS_DATE_UTC),
    valid_best_track_obs = sum(has_best_track_fields),
    valid_wind_radii_obs = sum(has_all_usa_fields),
    any_wind_radius = any(has_all_usa_fields & has_wind_radius),
    USA_LAT_missing_all = all(is.na(USA_LAT)),
    USA_LON_missing_all = all(is.na(USA_LON)),
    USA_WIND_missing_all = all(is.na(USA_WIND)),
    USA_ATCF_ID_missing_all = all(is.na(USA_ATCF_ID)),
    .groups = "drop"
  ) |>
  rename(STORM_ID = SID)

missing_field_flags <- paste0(usa_fields, "_missing_all")
audit$MISSING_USA_FIELDS <- vapply(seq_len(nrow(audit)), function(i) {
  missing_fields <- usa_fields[as.logical(audit[i, missing_field_flags])]
  collapse_or_na(missing_fields)
}, character(1))

audit <- audit |>
  mutate(
    missing_usa = !is.na(MISSING_USA_FIELDS),
    too_few_obs = valid_best_track_obs < 2L,
    missing_wind_radii = valid_wind_radii_obs >= 2L & !any_wind_radius
  )

# Identify storms excluded from best-track processing --------------------------
log_info("Reading locally generated storm tracks and metadata...")
best_track_storm_ids <- read_published_storm_ids(
  storm_tracks_dir,
  columns = "STORM_ID"
)
final_storm_ids <- read_published_storm_ids(
  storm_metadata_dir,
  columns = "STORM_ID"
)

distance_candidates <- audit |>
  filter(
    valid_best_track_obs >= 2L,
    !STORM_ID %in% best_track_storm_ids,
    !is.na(GENESIS_YEAR)
  ) |>
  select(STORM_ID, GENESIS_YEAR)

if (nrow(distance_candidates) > 0L) {
  log_info(
    "Calculating minimum centroid distances for {nrow(distance_candidates)} ",
    "excluded best-track storm(s)..."
  )
  candidate_tracks <- ibtracs |>
    filter(has_best_track_fields) |>
    inner_join(distance_candidates, by = c("SID" = "STORM_ID"))
  distances <- min_centroid_distances(candidate_tracks)
  audit <- audit |>
    left_join(distances, by = "STORM_ID")
} else {
  audit$MIN_STORM_TRACK_POINTS_DIST_TO_ANY_ADM2_POP_CENTROID_KM <- NA_real_
}

distance_column <- "MIN_STORM_TRACK_POINTS_DIST_TO_ANY_ADM2_POP_CENTROID_KM"
audit <- audit |>
  mutate(
    beyond_distance_threshold = !is.na(.data[[distance_column]]) &
      .data[[distance_column]] > max_storm_dist_km
  )

unexpected_exclusions <- audit |>
  filter(
    valid_best_track_obs >= 2L,
    !STORM_ID %in% best_track_storm_ids,
    !beyond_distance_threshold
  )
if (nrow(unexpected_exclusions) > 0L) {
  stop(
    "Found best-track-eligible storm(s) absent from local storm tracks ",
    "without ",
    "exceeding the distance threshold: ",
    paste(unexpected_exclusions$STORM_ID, collapse = ", ")
  )
}

# Assemble audit output --------------------------------------------------------
audit <- audit |>
  rowwise() |>
  mutate(
    EXCLUSION_REASONS = collapse_or_na(c(
      if (missing_usa) "MISSING_USA_FIELDS",
      if (too_few_obs) "NUM_OBS",
      if (missing_wind_radii) "MISSING_WIND_RADII_REQS",
      if (beyond_distance_threshold) {
        "MIN_STORM_TRACK_POINTS_DIST_TO_ANY_ADM2_POP_CENTROID_KM"
      }
    )),
    MIN_STORM_TRACK_POINTS_DIST_TO_ANY_ADM2_POP_CENTROID_KM = if_else(
      beyond_distance_threshold,
      .data[[distance_column]],
      NA_real_
    ),
    MISSING_USA_FIELDS = if_else(
      missing_usa,
      MISSING_USA_FIELDS,
      NA_character_
    ),
    NUM_OBS = if_else(
      too_few_obs,
      as.integer(valid_best_track_obs),
      NA_integer_
    ),
    MISSING_WIND_RADII_REQS = if_else(
      missing_wind_radii,
      "NO_USA_R34_R50_R64_VALUES",
      NA_character_
    )
  ) |>
  ungroup() |>
  filter(!is.na(EXCLUSION_REASONS)) |>
  select(
    STORM_ID,
    STORM_NAME,
    STORM_GENESIS_DATE_UTC,
    EXCLUSION_REASONS,
    MIN_STORM_TRACK_POINTS_DIST_TO_ANY_ADM2_POP_CENTROID_KM,
    MISSING_USA_FIELDS,
    NUM_OBS,
    MISSING_WIND_RADII_REQS
  ) |>
  arrange(STORM_GENESIS_DATE_UTC, STORM_ID)

# Write outputs ----------------------------------------------------------------
dir.create(output_dir, recursive = TRUE, showWarnings = FALSE)
write_csv(audit, output_path, na = "")

run_timestamp <- format(Sys.time(), "%Y-%m-%d %H:%M:%S %Z")
audit_from_csv <- read_csv(output_path, show_col_types = FALSE)
write_readme(
  audit = audit_from_csv,
  all_storm_ids = unique(ibtracs$SID),
  final_storm_ids = final_storm_ids,
  best_track_storm_ids = best_track_storm_ids,
  run_timestamp = run_timestamp
)

fully_excluded <- sum(!audit$STORM_ID %in% final_storm_ids)
log_info(
  "Wrote {nrow(audit)} component-level exclusion row(s) to {output_path}"
)
log_info("Wrote exclusion audit report to {readme_path}")
log_info(
  "{fully_excluded} audited storm(s) are absent from final wind metadata"
)
