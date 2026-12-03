"""
h_finalize_precip_data.py
Aggregates hourly UTC precipitation data into local daily ADM2 exposures.

For each year present in
data/intermediate/04_precip/g_hourly_precip_data_per_year, this script
writes:
  data/final/04_precip/YYYY.parquet

Each output has columns: ADM2_ID, LOCAL_DATE, PRECIP_MM.

ADM2s listed in era5land_mask/masked_adm2.csv (entirely inside the ERA5-Land
land-sea mask, so all-NA in the ERA5-Land hourly parquets) are taken from the
ERA5 backup parquets in era5_backup_hourly/ instead. Every ADM2 comes from
exactly one source.
"""

import argparse
import logging
import re
import sys
from pathlib import Path
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

import pandas as pd

from helpers.utils import ROOT_DIR, init_logging  # noqa: E402

# Paths ------------------------------------------------------------------------
INT_DIR = ROOT_DIR / "data" / "intermediate"
FINAL_DIR = ROOT_DIR / "data" / "final"

HOURLY_PRECIP_DIR = INT_DIR / "04_precip" / "g_hourly_precip_data_per_year"
BACKUP_PRECIP_DIR = INT_DIR / "04_precip" / "era5_backup_hourly"
MASKED_CSV = INT_DIR / "04_precip" / "era5land_mask" / "masked_adm2.csv"
POP_DIR = FINAL_DIR / "01_pop"
OUTPUT_DIR = FINAL_DIR / "04_precip"

HOUR_COLUMNS = [f"hour_{hour}_mm" for hour in range(24)]
INPUT_COLUMNS = ["shapeID", *HOUR_COLUMNS, "date"]
OUTPUT_COLUMNS = ["ADM2_ID", "LOCAL_DATE", "PRECIP_MM"]

# Logging ----------------------------------------------------------------------
init_logging("4h")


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


def load_timezones(year: int) -> dict[str, str]:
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

    timezone_rows = pop.dropna(subset=["TIMEZONE"])
    return dict(
        zip(
            timezone_rows["ADM2_ID"].astype(str),
            timezone_rows["TIMEZONE"].astype(str),
        )
    )


def valid_timezone_name(tz_name: str, year: int) -> str:
    try:
        ZoneInfo(tz_name)
    except ZoneInfoNotFoundError:
        logging.warning(
            f"  * {year}: invalid TIMEZONE {tz_name!r}; falling back to UTC"
        )
        return "UTC"
    return tz_name


def read_hourly_precip(path: Path, year: int) -> pd.DataFrame:
    df = pd.read_parquet(path)
    check_required_columns(df, INPUT_COLUMNS, path)

    out = df[INPUT_COLUMNS].copy()
    out["ADM2_ID"] = out["shapeID"].astype(str)
    out["UTC_DATE"] = pd.to_datetime(out["date"], utc=True, errors="coerce")

    invalid_date = out["UTC_DATE"].isna() & out["date"].notna()
    if invalid_date.any():
        logging.warning(
            f"  * {year}: dropping {invalid_date.sum()} row(s) from {path.name} "
            "with unparseable UTC date values"
        )
        out = out.loc[~invalid_date].copy()

    return out[["ADM2_ID", "UTC_DATE", *HOUR_COLUMNS]]


def aggregate_timezone_hours(
    df: pd.DataFrame,
    tz_name: str,
    year: int,
    nan_adm2_ids: set[str],
) -> pd.DataFrame:
    parts = []
    base_utc = df["UTC_DATE"]

    for hour, col in enumerate(HOUR_COLUMNS):
        local_datetimes = (base_utc + pd.to_timedelta(hour, unit="h")).dt.tz_convert(
            tz_name
        )
        keep = local_datetimes.dt.year.eq(year)

        if not keep.any():
            continue

        hour_values = pd.to_numeric(df.loc[keep, col], errors="coerce")
        # NaN here means either an unparseable raw value, or (the common
        # case) exact_extract's weighted_mean found no valid ERA5-Land land
        # cell overlapping this ADM2 (e.g. small coastal/island shapes).
        # Kept as NaN (not filled with 0) so "no data" stays distinguishable
        # from a confirmed zero; the daily sums use min_count=1 to propagate it.
        nan_adm2_ids.update(df.loc[keep, "ADM2_ID"][hour_values.isna()])

        parts.append(
            pd.DataFrame(
                {
                    "ADM2_ID": df.loc[keep, "ADM2_ID"].to_numpy(),
                    "LOCAL_DATE": local_datetimes.loc[keep].dt.date.to_numpy(),
                    "PRECIP_MM": hour_values.to_numpy(),
                }
            )
        )

    if not parts:
        return pd.DataFrame(columns=OUTPUT_COLUMNS)

    return (
        pd.concat(parts, ignore_index=True)
        .groupby(["ADM2_ID", "LOCAL_DATE"], as_index=False, sort=False)["PRECIP_MM"]
        .sum(min_count=1)
    )


def aggregate_file(
    path: Path,
    year: int,
    timezone_map: dict[str, str],
    warned_missing_timezones: set[str],
    nan_adm2_ids: set[str],
    keep_ids: set[str] | None = None,
    drop_ids: set[str] | None = None,
) -> pd.DataFrame:
    df = read_hourly_precip(path, year)
    if keep_ids is not None:
        df = df.loc[df["ADM2_ID"].isin(keep_ids)]
    if drop_ids:
        df = df.loc[~df["ADM2_ID"].isin(drop_ids)]
    df["TIMEZONE"] = df["ADM2_ID"].map(timezone_map)

    missing_timezone_ids = set(df.loc[df["TIMEZONE"].isna(), "ADM2_ID"].unique())
    for adm2_id in sorted(missing_timezone_ids - warned_missing_timezones):
        logging.warning(
            f"  * {year}: ADM2_ID {adm2_id} missing TIMEZONE; falling back to UTC"
        )
    warned_missing_timezones.update(missing_timezone_ids)
    df["TIMEZONE"] = df["TIMEZONE"].fillna("UTC")

    parts = []
    for tz_name, idx in df.groupby("TIMEZONE", dropna=False).groups.items():
        tz_name = valid_timezone_name(str(tz_name), year)
        aggregated = aggregate_timezone_hours(df.loc[idx], tz_name, year, nan_adm2_ids)
        if not aggregated.empty:
            parts.append(aggregated)

    if not parts:
        return pd.DataFrame(columns=OUTPUT_COLUMNS)

    return pd.concat(parts, ignore_index=True)


def hourly_paths_for_year(year: int, directory: Path = HOURLY_PRECIP_DIR) -> list[Path]:
    paths = []
    for input_year in range(year - 1, year + 2):
        path = directory / f"{input_year}.parquet"
        if path.exists():
            paths.append(path)
    return paths


def load_masked_ids() -> set[str]:
    if not MASKED_CSV.exists():
        logging.warning(
            f"  * {MASKED_CSV} not found; no ERA5 backup merge, masked ADM2s stay NA"
        )
        return set()
    return set(pd.read_csv(MASKED_CSV, dtype={"ADM2_ID": str})["ADM2_ID"])


def process_year(year: int) -> None:
    output_path = OUTPUT_DIR / f"{year}.parquet"

    logging.info(f"Finalizing precipitation data for {year}...")
    timezone_map = load_timezones(year)
    logging.info(f"  * Timezones mapped: {len(timezone_map)} ADM2(s)")

    input_paths = hourly_paths_for_year(year)
    if not input_paths:
        logging.warning(f"Skipping {year}; no hourly precipitation inputs found")
        return

    missing_adjacent = [
        y
        for y in (year - 1, year + 1)
        if not (HOURLY_PRECIP_DIR / f"{y}.parquet").exists()
    ]
    for missing_year in missing_adjacent:
        logging.info(
            f"  * Missing adjacent UTC-year input {missing_year}; "
            "local year-edge days will use available hours only"
        )

    masked_ids = load_masked_ids()
    backup_paths = hourly_paths_for_year(year, BACKUP_PRECIP_DIR) if masked_ids else []
    if masked_ids and not backup_paths:
        logging.error(
            f"  * {year}: {len(masked_ids)} masked ADM2(s) but no ERA5 backup parquet "
            f"in {BACKUP_PRECIP_DIR}; run k_download_era5_backup.py first"
        )
        sys.exit(1)

    warned_missing_timezones: set[str] = set()
    nan_adm2_ids: set[str] = set()
    parts = [
        aggregate_file(
            path, year, timezone_map, warned_missing_timezones, nan_adm2_ids,
            drop_ids=masked_ids,
        )
        for path in input_paths
    ] + [
        aggregate_file(
            path, year, timezone_map, warned_missing_timezones, nan_adm2_ids,
            keep_ids=masked_ids,
        )
        for path in backup_paths
    ]
    parts = [part for part in parts if not part.empty]

    if nan_adm2_ids:
        logging.warning(
            f"  * {year}: {len(nan_adm2_ids)} ADM2(s) had at least one hour with "
            "no valid precipitation value (e.g. no ERA5-Land land coverage); "
            "those hours were kept as NA"
        )

    if parts:
        result = (
            pd.concat(parts, ignore_index=True)
            .groupby(["ADM2_ID", "LOCAL_DATE"], as_index=False, sort=True)["PRECIP_MM"]
            .sum(min_count=1)
        )
    else:
        result = pd.DataFrame(columns=OUTPUT_COLUMNS)

    if masked_ids:
        filled = set(result.loc[result["PRECIP_MM"].notna(), "ADM2_ID"]) & masked_ids
        logging.info(f"  * ERA5 backup: {len(filled)}/{len(masked_ids)} masked ADM2(s) filled")
        missing = masked_ids - filled
        if missing:
            logging.error(
                f"  * {year}: {len(missing)} masked ADM2(s) have no ERA5 backup data, "
                f"e.g. {', '.join(sorted(missing)[:10])}"
            )
            sys.exit(1)

    OUTPUT_DIR.mkdir(parents=True, exist_ok=True)
    tmp_path = output_path.with_name(f".{output_path.name}.tmp")
    if tmp_path.exists():
        tmp_path.unlink()

    result[OUTPUT_COLUMNS].to_parquet(tmp_path, compression="gzip")
    tmp_path.replace(output_path)
    logging.info(f"  * Wrote {len(result)} precipitation exposure row(s)")


def is_stale(year: int) -> bool:
    """Missing, or older than the mask list or an ERA5 backup parquet it reads.

    Catches a new/rebuilt mask and newly downloaded backup data for years
    whose final parquet already exists.
    """
    output_path = OUTPUT_DIR / f"{year}.parquet"
    if not output_path.exists():
        return True
    built = output_path.stat().st_mtime
    inputs = [MASKED_CSV, *hourly_paths_for_year(year, BACKUP_PRECIP_DIR)]
    return any(p.exists() and p.stat().st_mtime > built for p in inputs)


def input_years(requested_years: list[int] | None) -> list[int]:
    hourly_years = discover_years(HOURLY_PRECIP_DIR)
    pop_years = discover_years(POP_DIR)
    years = hourly_years

    if requested_years is not None:
        years &= set(requested_years)

    missing_pop = sorted(years - pop_years)
    for year in missing_pop:
        logging.warning(f"Skipping {year}; missing data/final/01_pop/{year}.parquet")

    return sorted(years & pop_years)


# Entry point ------------------------------------------------------------------
def main() -> None:
    parser = argparse.ArgumentParser(
        description="Finalize hourly UTC precipitation data into local daily exposures."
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

    pending = years if args.overwrite else [year for year in years if is_stale(year)]
    logging.info(f"{len(pending)}/{len(years)} years to finalize (missing or stale)")

    for year in pending:
        process_year(year)


if __name__ == "__main__":
    main()
