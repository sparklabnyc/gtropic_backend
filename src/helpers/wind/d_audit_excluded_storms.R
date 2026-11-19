# Package imports --------------------------------------------------------------
suppressPackageStartupMessages({
  library(arrow)
  library(dplyr)
  library(here)
  library(lubridate)
  library(readr)
})
source(here("src", "helpers", "utils.R"))
init_logging("2d")

# Constants --------------------------------------------------------------------
usa_fields <- c("USA_LAT", "USA_LON", "USA_WIND", "USA_ATCF_ID")
best_track_fields <- c("SID", "NAME", "SEASON", "ISO_TIME", usa_fields)

# Paths ------------------------------------------------------------------------
ibtracs_path <- here(raw_dir, "ibtracs.since1980.list.v04r01.csv")
output_dir <- here(final_dir, "02_wind", "excluded_storms")

# Read and prepare IBTrACS -----------------------------------------------------
log_info("Reading IBTrACS data for excluded-storm output...")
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
    has_best_track_fields = if_all(all_of(best_track_fields), ~ !is.na(.x))
  )

# Identify storms excluded from all final wind products ------------------------
# A storm is included in the parametric best-track path when at least two
# observations supply all fields used by a_gen_best_track_data.R. Report only
# storms that fail this gate: missing wind-radii data alone is not exclusion.
excluded_storms <- ibtracs |>
  group_by(SID) |>
  summarise(
    STORM_NAME = first(STORM_NAME[!is.na(STORM_NAME)], default = NA_character_),
    STORM_GENESIS_DATE_UTC = if (all(is.na(ISO_TIME))) {
      as.Date(NA)
    } else {
      as.Date(min(ISO_TIME, na.rm = TRUE))
    },
    VALID_BEST_TRACK_OBSERVATIONS = sum(has_best_track_fields),
    .groups = "drop"
  ) |>
  filter(
    VALID_BEST_TRACK_OBSERVATIONS < 2L,
    !is.na(STORM_GENESIS_DATE_UTC)
  ) |>
  transmute(
    STORM_ID = SID,
    STORM_NAME,
    STORM_GENESIS_DATE_UTC,
    GENESIS_YEAR = year(STORM_GENESIS_DATE_UTC)
  ) |>
  arrange(STORM_GENESIS_DATE_UTC, STORM_ID)

if (any(is.na(excluded_storms$GENESIS_YEAR))) {
  stop("Excluded storms must have a genesis year for yearly partitioning.")
}

# Write missing yearly outputs -------------------------------------------------
dir.create(output_dir, recursive = TRUE, showWarnings = FALSE)
expected_years <- sort(unique(excluded_storms$GENESIS_YEAR))
expected_paths <- here(output_dir, paste0(expected_years, ".parquet"))
already_done <- file.exists(expected_paths)
missing_years <- expected_years[!already_done]

log_info(
  "{sum(already_done)}/{length(expected_years)} excluded-storm output files ",
  "already exist"
)
log_info("{length(missing_years)} files to generate")

if (length(missing_years) > 0L) {
  excluded_storms |>
    filter(GENESIS_YEAR %in% missing_years) |>
    group_by(GENESIS_YEAR) |>
    group_walk(function(year_storms, year_key) {
      year <- year_key$GENESIS_YEAR[[1]]
      output_path <- here(output_dir, paste0(year, ".parquet"))
      arrow::write_parquet(
        year_storms |>
          select(STORM_ID, STORM_NAME, STORM_GENESIS_DATE_UTC) |>
          arrange(STORM_GENESIS_DATE_UTC, STORM_ID),
        output_path,
        compression = "gzip"
      )
    })
}

log_info("Excluded-storm output generation complete.")
