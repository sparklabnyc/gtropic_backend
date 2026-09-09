"""
c_finalize_wind_data.py
Combines best-track and wind-radii wind exposure outputs into final datasets.

For each year present in data/intermediate/02_wind/a_best_track_data or
data/intermediate/02_wind/b_wind_radii_data, this script writes:
  data/final/02_wind/exposures/YYYY.parquet
  data/final/02_wind/storm_metadata/YYYY.parquet
  data/final/02_wind/zero_pairs/YYYY.parquet
"""

import argparse
import logging
import re
import sys
from pathlib import Path

import pandas as pd

from helpers.utils import ROOT_DIR, init_logging  # noqa: E402

# Paths ------------------------------------------------------------------------
INT_DIR = ROOT_DIR / "data" / "intermediate"
FINAL_DIR = ROOT_DIR / "data" / "final"

BEST_TRACK_DIR = INT_DIR / "02_wind" / "a_best_track_data"
WIND_RADII_DIR = INT_DIR / "02_wind" / "b_wind_radii_data"
POP_DIR = FINAL_DIR / "01_pop"

EXPOSURE_DIR = FINAL_DIR / "02_wind" / "exposures"
STORM_METADATA_DIR = FINAL_DIR / "02_wind" / "storm_metadata"
ZERO_PAIRS_DIR = FINAL_DIR / "02_wind" / "zero_pairs"

KEY_COLUMNS = ["ADM2_ID", "STORM_ID"]
EXPOSURE_COLUMNS = [
    "VMAX_SUST_MS",
    "SUST_DUR_MINUTES",
    "VMAX_GUST_MS",
    "GUST_DUR_MINUTES",
    "WIND_RADII_VMAX_SUST_MS",
    "WIND_RADII_SUST_DUR_MINUTES",
]
FINAL_COLUMNS = [
    "ADM2_ID",
    "STORM_ID",
    "LOCAL_DATETIME_STORM_CLOSEST",
    "LOCAL_DATETIME_MAX_WIND",
    "STORM_DIST_KM",
    "VMAX_SUST_MS",
    "SUST_DUR_MINUTES",
    "VMAX_GUST_MS",
    "GUST_DUR_MINUTES",
    "WIND_RADII_VMAX_SUST_MS",
    "WIND_RADII_SUST_DUR_MINUTES",
]
STORM_METADATA_COLUMNS = [
    "STORM_ID",
    "STORM_NAME",
    "USA_ATCF_ID",
    "STORM_GENESIS_DATE_UTC",
]
ZERO_PAIR_COLUMNS = [
    "ADM2_ID",
    "STORM_ID",
    "LOCAL_DATETIME_STORM_CLOSEST",
    "STORM_DIST_KM",
]

BEST_TRACK_COLUMNS = KEY_COLUMNS + [
    "DATETIME_STORM_CLOSEST",
    "DATETIME_MAX_WIND",
    "STORM_DIST_KM",
    "VMAX_SUST_MS",
    "SUST_DUR_MINUTES",
    "VMAX_GUST_MS",
    "GUST_DUR_MINUTES",
    "STORM_NAME",
    "USA_ATCF_ID",
    "STORM_GENESIS_DATE_UTC",
]
WIND_RADII_COLUMNS = KEY_COLUMNS + [
    "DATETIME_STORM_CLOSEST",
    "STORM_DIST_KM",
    "WIND_RADII_VMAX_SUST_MS",
    "WIND_RADII_SUST_DUR_MINUTES",
    "STORM_NAME",
    "USA_ATCF_ID",
    "STORM_GENESIS_DATE_UTC",
]

# Logging ----------------------------------------------------------------------
init_logging("2c")


# Helpers ----------------------------------------------------------------------
def parse_year_range(s: str) -> list[int]:
    m = re.fullmatch(r"\s*(\d{4})\s*-\s*(\d{4})\s*", s)
    if not m:
        raise argparse.ArgumentTypeError(f"Expected YYYY-YYYY, got: {s!r}")
    a, b = int(m.group(1)), int(m.group(2))
    if a > b:
        raise argparse.ArgumentTypeError(f"Empty range: {s!r}")
    return list(range(a, b + 1))


def discover_years(directory: Path) -> set[int]:
    years = set()
    if not directory.exists():
        logging.warning(f"Input directory does not exist: {directory}")
        return years

    for path in sorted(directory.glob("*.parquet")):
        m = re.fullmatch(r"(\d{4})", path.stem)
        if m:
            years.add(int(m.group(1)))
    return years


def check_required_columns(df: pd.DataFrame, columns: list[str], path: Path) -> None:
    missing = [col for col in columns if col not in df.columns]
    if missing:
        raise ValueError(f"{path} missing required columns: {missing}")


def read_parquet_or_empty(path: Path, columns: list[str]) -> pd.DataFrame:
    if not path.exists():
        logging.warning(f"Missing input: {path}")
        return pd.DataFrame(columns=columns)

    df = pd.read_parquet(path)
    check_required_columns(df, columns, path)
    return df[columns].copy()


def coalesce_columns(df: pd.DataFrame, columns: list[str]) -> pd.Series:
    present = [col for col in columns if col in df.columns]
    if not present:
        return pd.Series(pd.NA, index=df.index, dtype="object")

    out = df[present[0]].copy()
    for col in present[1:]:
        out = out.combine_first(df[col])
    return out


def load_timezones(year: int) -> pd.DataFrame:
    pop_path = POP_DIR / f"{year}.parquet"
    pop = pd.read_parquet(pop_path)
    check_required_columns(pop, ["ADM2_ID", "TIMEZONE"], pop_path)

    duplicate_mask = pop["ADM2_ID"].duplicated(keep="first")
    if duplicate_mask.any():
        logging.warning(
            f"  * {pop_path.name}: dropping {duplicate_mask.sum()} duplicate "
            "ADM2_ID timezone row(s)"
        )
        pop = pop.loc[~duplicate_mask].copy()

    return pop[["ADM2_ID", "TIMEZONE"]].copy()


def local_iso_datetimes(
    df: pd.DataFrame,
    datetime_col: str,
    timezone_col: str,
    year: int,
) -> pd.Series:
    utc_datetimes = pd.to_datetime(df[datetime_col], utc=True, errors="coerce")
    invalid = utc_datetimes.isna() & df[datetime_col].notna()
    if invalid.any():
        logging.warning(
            f"  * {year}: {invalid.sum()} non-null {datetime_col} value(s) "
            "could not be parsed as UTC"
        )

    out = pd.Series(pd.NA, index=df.index, dtype="object")

    def format_local_datetime(value: pd.Timestamp) -> object:
        if pd.isna(value):
            return pd.NA
        formatted = value.strftime("%Y-%m-%dT%H:%M:%S%z")
        return f"{formatted[:-2]}:{formatted[-2:]}"

    for tz_name, idx in df.groupby(timezone_col, dropna=True).groups.items():
        converted = utc_datetimes.loc[idx].dt.tz_convert(tz_name)
        out.loc[idx] = converted.map(format_local_datetime)
    return out


def merge_wind_inputs(year: int) -> pd.DataFrame:
    best_path = BEST_TRACK_DIR / f"{year}.parquet"
    radii_path = WIND_RADII_DIR / f"{year}.parquet"

    best = read_parquet_or_empty(best_path, BEST_TRACK_COLUMNS)
    radii = read_parquet_or_empty(radii_path, WIND_RADII_COLUMNS)

    merged = best.merge(
        radii,
        on=KEY_COLUMNS,
        how="outer",
        suffixes=("_BEST", "_RADII"),
    )

    out = merged[KEY_COLUMNS].copy()
    out["DATETIME_STORM_CLOSEST"] = coalesce_columns(
        merged, ["DATETIME_STORM_CLOSEST_BEST", "DATETIME_STORM_CLOSEST_RADII"]
    )
    out["DATETIME_MAX_WIND"] = coalesce_columns(merged, ["DATETIME_MAX_WIND"])
    out["STORM_DIST_KM"] = coalesce_columns(
        merged, ["STORM_DIST_KM_BEST", "STORM_DIST_KM_RADII"]
    )

    for col in EXPOSURE_COLUMNS:
        out[col] = coalesce_columns(merged, [col])

    out["STORM_NAME"] = coalesce_columns(
        merged, ["STORM_NAME_BEST", "STORM_NAME_RADII"]
    )
    out["USA_ATCF_ID"] = coalesce_columns(
        merged, ["USA_ATCF_ID_BEST", "USA_ATCF_ID_RADII"]
    )
    out["STORM_GENESIS_DATE_UTC"] = coalesce_columns(
        merged, ["STORM_GENESIS_DATE_UTC_BEST", "STORM_GENESIS_DATE_UTC_RADII"]
    )

    return out


def process_year(year: int, overwrite: bool) -> None:
    exposure_path = EXPOSURE_DIR / f"{year}.parquet"
    metadata_path = STORM_METADATA_DIR / f"{year}.parquet"
    zero_pairs_path = ZERO_PAIRS_DIR / f"{year}.parquet"

    if (
        exposure_path.exists()
        and metadata_path.exists()
        and zero_pairs_path.exists()
        and not overwrite
    ):
        logging.info(f"Skipping {year}; all outputs already exist")
        return

    logging.info(f"Finalizing wind data for {year}...")
    wind = merge_wind_inputs(year)

    for col in EXPOSURE_COLUMNS:
        if col not in wind.columns:
            wind[col] = pd.NA

    wind["STORM_GENESIS_DATE_UTC"] = pd.to_datetime(
        wind["STORM_GENESIS_DATE_UTC"], errors="coerce"
    ).dt.date
    metadata = wind[STORM_METADATA_COLUMNS].drop_duplicates().reset_index(drop=True)
    # Treat join-introduced NAs as zeros for filtering zero-exposure pairs.
    zero_mask = wind[EXPOSURE_COLUMNS].fillna(0).eq(0).all(axis=1)
    zero_pairs = (
        wind.loc[zero_mask, KEY_COLUMNS + ["DATETIME_STORM_CLOSEST", "STORM_DIST_KM"]]
        .drop_duplicates()
        .reset_index(drop=True)
    )
    exposures = wind.loc[~zero_mask].copy()

    timezones = load_timezones(year)
    zero_pairs = zero_pairs.merge(timezones, on="ADM2_ID", how="left")
    zero_pairs["LOCAL_DATETIME_STORM_CLOSEST"] = local_iso_datetimes(
        zero_pairs, "DATETIME_STORM_CLOSEST", "TIMEZONE", year
    )

    exposures = exposures.merge(timezones, on="ADM2_ID", how="left")
    missing_timezone = exposures["TIMEZONE"].isna()
    if missing_timezone.any():
        sample = ", ".join(
            exposures.loc[missing_timezone, "ADM2_ID"]
            .drop_duplicates()
            .head(5)
            .astype(str)
        )
        logging.warning(
            f"  * {year}: {missing_timezone.sum()} row(s) missing TIMEZONE; "
            f"sample ADM2_ID(s): {sample}"
        )

    exposures["LOCAL_DATETIME_STORM_CLOSEST"] = local_iso_datetimes(
        exposures, "DATETIME_STORM_CLOSEST", "TIMEZONE", year
    )
    exposures["LOCAL_DATETIME_MAX_WIND"] = local_iso_datetimes(
        exposures, "DATETIME_MAX_WIND", "TIMEZONE", year
    )
    zero_pairs = zero_pairs.sort_values(
        ["STORM_ID", "STORM_DIST_KM"], kind="mergesort"
    ).reset_index(drop=True)

    EXPOSURE_DIR.mkdir(parents=True, exist_ok=True)
    STORM_METADATA_DIR.mkdir(parents=True, exist_ok=True)
    ZERO_PAIRS_DIR.mkdir(parents=True, exist_ok=True)

    exposures[FINAL_COLUMNS].to_parquet(exposure_path, compression="gzip")
    metadata[STORM_METADATA_COLUMNS].to_parquet(metadata_path, compression="gzip")
    zero_pairs[ZERO_PAIR_COLUMNS].to_parquet(zero_pairs_path, compression="gzip")

    logging.info(
        f"  * Wrote {len(exposures)} exposure row(s), "
        f"{len(metadata)} storm metadata row(s), and "
        f"{len(zero_pairs)} zero pair row(s)"
    )


def input_years(requested_years: list[int] | None) -> list[int]:
    best_years = discover_years(BEST_TRACK_DIR)
    radii_years = discover_years(WIND_RADII_DIR)
    pop_years = discover_years(POP_DIR)
    years = best_years | radii_years

    if requested_years is not None:
        years &= set(requested_years)

    missing_pop = sorted(years - pop_years)
    for year in missing_pop:
        logging.warning(f"Skipping {year}; missing data/final/01_pop/{year}.parquet")

    return sorted(years & pop_years)


# Entry point ------------------------------------------------------------------
def main() -> None:
    parser = argparse.ArgumentParser(
        description="Finalize best-track and wind-radii wind exposure parquet files."
    )
    parser.add_argument(
        "--years",
        type=parse_year_range,
        default=None,
        metavar="YYYY-YYYY",
        help="Year range to process (e.g. 1980-2026). Defaults to all input years.",
    )
    parser.add_argument(
        "--overwrite",
        action="store_true",
        help="Overwrite existing output parquet files.",
    )
    args = parser.parse_args()

    years = input_years(args.years)
    if not years:
        logging.error("No years to process after checking required inputs.")
        sys.exit(1)

    logging.info(f"{len(years)} year(s) available to finalize")
    for year in years:
        process_year(year, args.overwrite)


if __name__ == "__main__":
    main()
