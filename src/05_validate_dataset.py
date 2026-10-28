"""Validate finalized G-TROPIC dataset invariants before Dataverse upload."""

from __future__ import annotations

import argparse
import logging
import re
import shutil
import sys
import tempfile
from collections.abc import Callable
from pathlib import Path

import geopandas as gpd
import pyarrow.parquet as pq
import pandas as pd

from helpers.utils import ROOT_DIR, init_logging


DEFAULT_DATA_DIR = ROOT_DIR / "data" / "final"
DEFAULT_PRECIP_VALIDATION_DIR = ROOT_DIR / "data" / "final_validation" / "04_precip"
PRECIP_VALIDATION_MIN_STORM_AGE_DAYS = 45
LOCAL_DATETIME_RE = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}[+-]\d{2}:\d{2}$")
YEAR_FILE_RE = re.compile(r"^(\d{4})\.parquet$")
STORM_TABLES = {
    "exposures": Path("02_wind/exposures"),
    "zero_pairs": Path("02_wind/zero_pairs"),
    "storm_metadata": Path("02_wind/storm_metadata"),
    "storm_tracks": Path("02_wind/storm_tracks"),
}
EXCLUDED_STORMS_DIR = Path("02_wind/excluded_storms")
EXCLUDED_STORM_COLUMNS = [
    "STORM_ID",
    "STORM_NAME",
    "STORM_GENESIS_DATE_UTC",
]


class ValidationError(Exception):
    """Raised when a QA invariant fails."""


def _parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Validate finalized G-TROPIC data products before upload."
    )
    parser.add_argument(
        "--data-dir",
        type=Path,
        default=DEFAULT_DATA_DIR,
        help="Final data directory to validate (default: data/final).",
    )
    parser.add_argument(
        "--warn-only",
        action="store_true",
        help="Log failed QA checks but exit zero instead of halting the pipeline.",
    )
    parser.add_argument(
        "--precip-radius-km",
        type=float,
        default=500.0,
        help="Maximum storm-to-ADM2 distance for precipitation validation (default: 500).",
    )
    parser.add_argument(
        "--precip-days-before",
        type=int,
        default=2,
        help="Local days before closest storm time to include (default: 2).",
    )
    parser.add_argument(
        "--precip-days-after",
        type=int,
        default=1,
        help="Local days after closest storm time to include (default: 1).",
    )
    parser.add_argument(
        "--warning-precip-mm-sum-max-threshold",
        type=float,
        default=0.0,
        help=(
            "Write storms with PRECIP_MM_SUM_MAX at or below this value to "
            "summary_warnings.csv (default: 0)."
        ),
    )
    return parser.parse_args()


def _year_files(directory: Path) -> list[Path]:
    if not directory.exists():
        logging.warning("Missing directory: %s", directory)
        return []
    return sorted(
        path for path in directory.glob("*.parquet") if YEAR_FILE_RE.match(path.name)
    )


def _year_from_path(path: Path) -> int:
    match = YEAR_FILE_RE.match(path.name)
    if not match:
        raise ValueError(f"Expected YYYY.parquet path, got {path}")
    return int(match.group(1))


def _read(path: Path, columns: list[str] | None = None) -> pd.DataFrame:
    if not path.exists():
        raise ValidationError(f"Missing required file: {path}")
    return pd.read_parquet(path, columns=columns)


def _available_columns(path: Path) -> set[str]:
    if not path.exists():
        raise ValidationError(f"Missing required file: {path}")
    return set(pq.read_schema(path).names)


def _require_columns(df: pd.DataFrame, path: Path, columns: list[str]) -> None:
    missing = [col for col in columns if col not in df.columns]
    if missing:
        raise ValidationError(f"{path} missing required columns: {missing}")


def _adm2_ids(data_dir: Path) -> set[str]:
    path = data_dir / "metadata" / "adm2.parquet"
    adm2 = _read(path, ["ADM2_ID"])
    return set(adm2["ADM2_ID"].astype(str))


def _storm_metadata_by_year(data_dir: Path) -> dict[int, pd.DataFrame]:
    out = {}
    for path in _year_files(data_dir / STORM_TABLES["storm_metadata"]):
        df = _read(path)
        _require_columns(df, path, ["STORM_ID", "STORM_GENESIS_DATE_UTC"])
        out[_year_from_path(path)] = df
    return out


def check_storm_ids_unique_by_year(data_dir: Path) -> None:
    for table, rel_dir in STORM_TABLES.items():
        seen: dict[str, int] = {}
        duplicates: list[str] = []
        for path in _year_files(data_dir / rel_dir):
            year = _year_from_path(path)
            df = _read(path, ["STORM_ID"])
            _require_columns(df, path, ["STORM_ID"])
            for storm_id in df["STORM_ID"].dropna().astype(str).unique():
                if storm_id in seen and seen[storm_id] != year:
                    duplicates.append(f"{storm_id} ({seen[storm_id]}, {year})")
                seen[storm_id] = year
        if duplicates:
            raise ValidationError(
                f"{table}: STORM_ID appears in multiple yearly files: {duplicates[:10]}"
            )


def check_genesis_year_matches_file(data_dir: Path) -> None:
    failures = []
    for path in _year_files(data_dir / STORM_TABLES["storm_metadata"]):
        year = _year_from_path(path)
        df = _read(path, ["STORM_ID", "STORM_GENESIS_DATE_UTC"])
        dates = pd.to_datetime(df["STORM_GENESIS_DATE_UTC"], errors="coerce")
        bad = dates.isna() | (dates.dt.year != year)
        if bad.any():
            failures.append(f"{path.name}: {bad.sum()} row(s)")
    if failures:
        raise ValidationError("Genesis year/file year mismatch: " + "; ".join(failures))


def check_storm_ids_have_metadata(data_dir: Path) -> None:
    metadata = _storm_metadata_by_year(data_dir)
    failures = []
    for table in ["exposures", "zero_pairs", "storm_tracks"]:
        for path in _year_files(data_dir / STORM_TABLES[table]):
            year = _year_from_path(path)
            df = _read(path, ["STORM_ID"])
            storm_ids = set(df["STORM_ID"].dropna().astype(str))
            metadata_ids = set(
                metadata.get(year, pd.DataFrame({"STORM_ID": []}))["STORM_ID"].astype(
                    str
                )
            )
            missing = storm_ids - metadata_ids
            if missing:
                failures.append(f"{table}/{path.name}: {len(missing)} missing")
    if failures:
        raise ValidationError(
            "Storm IDs missing from same-year metadata: " + "; ".join(failures)
        )


def check_excluded_storms_absent_from_metadata(data_dir: Path) -> None:
    excluded_dir = data_dir / EXCLUDED_STORMS_DIR
    if not excluded_dir.exists():
        raise ValidationError(f"Missing required directory: {excluded_dir}")

    metadata_ids = set()
    for metadata in _storm_metadata_by_year(data_dir).values():
        metadata_ids.update(metadata["STORM_ID"].dropna().astype(str))

    failures = []
    for path in _year_files(excluded_dir):
        columns = _available_columns(path)
        if columns != set(EXCLUDED_STORM_COLUMNS):
            failures.append(f"{path.name}: unexpected schema")
            continue
        excluded = _read(path, EXCLUDED_STORM_COLUMNS)
        excluded_ids = set(excluded["STORM_ID"].dropna().astype(str))
        overlap = excluded_ids & metadata_ids
        if overlap:
            failures.append(f"{path.name}: {len(overlap)} also in storm metadata")
    if failures:
        raise ValidationError(
            "Excluded storm metadata overlap or schema failure: " + "; ".join(failures)
        )


def check_exposures_zero_pairs_disjoint(data_dir: Path) -> None:
    failures = []
    exposure_dir = data_dir / STORM_TABLES["exposures"]
    zero_dir = data_dir / STORM_TABLES["zero_pairs"]
    for exposure_path in _year_files(exposure_dir):
        zero_path = zero_dir / exposure_path.name
        if not zero_path.exists():
            continue
        exposures = _read(exposure_path, ["ADM2_ID", "STORM_ID"])
        zero_pairs = _read(zero_path, ["ADM2_ID", "STORM_ID"])
        overlap = exposures.merge(zero_pairs, on=["ADM2_ID", "STORM_ID"], how="inner")
        if not overlap.empty:
            failures.append(f"{exposure_path.name}: {len(overlap)} overlapping pair(s)")
    if failures:
        raise ValidationError("Exposure/zero-pair overlaps: " + "; ".join(failures))


def check_adm2_ids_exist(data_dir: Path) -> None:
    valid_ids = _adm2_ids(data_dir)
    failures = []
    table_dirs = [Path("01_pop"), Path("03_flood"), Path("04_precip")] + [
        STORM_TABLES["exposures"],
        STORM_TABLES["zero_pairs"],
    ]
    for rel_dir in table_dirs:
        for path in _year_files(data_dir / rel_dir):
            if "ADM2_ID" not in _available_columns(path):
                continue
            df = _read(path, ["ADM2_ID"])
            unknown = set(df["ADM2_ID"].dropna().astype(str)) - valid_ids
            if unknown:
                failures.append(
                    f"{rel_dir}/{path.name}: {len(unknown)} unknown ADM2_ID(s)"
                )
    if failures:
        raise ValidationError("Unknown ADM2_ID values: " + "; ".join(failures))


def check_geometry_adm2_sets(data_dir: Path) -> None:
    valid_ids = _adm2_ids(data_dir)
    failures = []
    for filename in ["adm2_geometry.parquet", "adm2_geometry_simplified.parquet"]:
        path = data_dir / "metadata" / filename
        geometry = gpd.read_parquet(path, columns=["ADM2_ID", "geometry"])
        ids = set(geometry["ADM2_ID"].astype(str))
        if ids != valid_ids:
            failures.append(
                f"{filename}: {len(valid_ids - ids)} missing, {len(ids - valid_ids)} extra"
            )
    if failures:
        raise ValidationError("Geometry ADM2_ID set mismatch: " + "; ".join(failures))


def check_local_datetime_contract(data_dir: Path) -> None:
    failures = []
    for table in ["exposures", "zero_pairs"]:
        for path in _year_files(data_dir / STORM_TABLES[table]):
            df = _read(path, ["LOCAL_DATETIME_STORM_CLOSEST"])
            values = df["LOCAL_DATETIME_STORM_CLOSEST"]
            missing = values.isna().sum()
            matches = values.dropna().astype(str).str.match(LOCAL_DATETIME_RE)
            bad_format = (~matches).sum()
            if missing or bad_format:
                failures.append(
                    f"{table}/{path.name}: {missing} missing, {bad_format} bad format"
                )
    if failures:
        raise ValidationError(
            "LOCAL_DATETIME_STORM_CLOSEST contract failed: " + "; ".join(failures)
        )


def check_local_date_sane_window(data_dir: Path) -> None:
    metadata = _storm_metadata_by_year(data_dir)
    qa_dir = ROOT_DIR / "data" / "qa_checks" / "check_local_date_sane_window"
    failures = []
    for table in ["exposures", "zero_pairs"]:
        for path in _year_files(data_dir / STORM_TABLES[table]):
            year = _year_from_path(path)
            df = _read(path, ["STORM_ID", "ADM2_ID", "LOCAL_DATETIME_STORM_CLOSEST"])
            meta = metadata.get(year)
            if meta is None:
                continue
            merged = df.merge(
                meta[["STORM_ID", "STORM_GENESIS_DATE_UTC"]], on="STORM_ID", how="left"
            )
            local_dates = pd.to_datetime(
                merged["LOCAL_DATETIME_STORM_CLOSEST"].astype(str).str[:10],
                errors="coerce",
            )
            genesis_dates = pd.to_datetime(
                merged["STORM_GENESIS_DATE_UTC"], errors="coerce"
            )
            delta_days = (local_dates - genesis_dates).dt.days.abs()
            bad = delta_days.isna() | (delta_days > 60)
            if bad.any():
                qa_path = qa_dir / table / path.name
                qa_path.parent.mkdir(parents=True, exist_ok=True)
                bad_rows = merged.loc[
                    bad,
                    [
                        "STORM_ID",
                        "ADM2_ID",
                        "STORM_GENESIS_DATE_UTC",
                        "LOCAL_DATETIME_STORM_CLOSEST",
                    ],
                ].copy()
                bad_rows["UTC_DATETIME_STORM_CLOSEST"] = pd.to_datetime(
                    bad_rows["LOCAL_DATETIME_STORM_CLOSEST"], errors="coerce", utc=True
                )
                bad_rows = bad_rows[
                    [
                        "STORM_ID",
                        "ADM2_ID",
                        "STORM_GENESIS_DATE_UTC",
                        "LOCAL_DATETIME_STORM_CLOSEST",
                        "UTC_DATETIME_STORM_CLOSEST",
                    ]
                ]
                bad_rows.to_parquet(qa_path, compression="gzip", index=False)
                failures.append(f"{table}/{path.name}: {bad.sum()} row(s)")
    if failures:
        raise ValidationError(
            "Local closest date outside +/-60 day genesis window: "
            + "; ".join(failures)
        )


def check_flood_dates(data_dir: Path) -> None:
    failures = []
    for path in _year_files(data_dir / "03_flood"):
        df = _read(path)
        if not {"FLOOD_START_DATE", "FLOOD_END_DATE"}.issubset(df.columns):
            continue
        starts = pd.to_datetime(df["FLOOD_START_DATE"], errors="coerce")
        ends = pd.to_datetime(df["FLOOD_END_DATE"], errors="coerce")
        bad = starts.notna() & ends.notna() & (ends < starts)
        if bad.any():
            failures.append(f"{path.name}: {bad.sum()} row(s)")
    if failures:
        raise ValidationError(
            "Flood end date precedes start date: " + "; ".join(failures)
        )


def check_track_coordinates(data_dir: Path) -> None:
    failures = []
    for path in _year_files(data_dir / STORM_TABLES["storm_tracks"]):
        df = _read(path, ["LAT", "LON"])
        bad_lon = df["LON"].isna() | ~df["LON"].between(-180, 180)
        bad_lat = df["LAT"].isna() | ~df["LAT"].between(-90, 90)
        if bad_lon.any() or bad_lat.any():
            failures.append(
                f"{path.name}: {bad_lon.sum()} bad LON, {bad_lat.sum()} bad LAT"
            )
    if failures:
        raise ValidationError("Track coordinate bounds failed: " + "; ".join(failures))


def check_simplified_geometry_valid(data_dir: Path) -> None:
    valid_ids = _adm2_ids(data_dir)
    path = data_dir / "metadata" / "adm2_geometry_simplified.parquet"
    geometry = gpd.read_parquet(path, columns=["ADM2_ID", "geometry"])
    invalid = ~geometry.is_valid
    ids = set(geometry["ADM2_ID"].astype(str))
    if invalid.any() or ids != valid_ids:
        raise ValidationError(
            f"Simplified geometry invalid={invalid.sum()}, "
            f"missing_ids={len(valid_ids - ids)}, extra_ids={len(ids - valid_ids)}"
        )


def _storm_pair_rows(data_dir: Path, year: int) -> pd.DataFrame:
    """Read the union of exposure and zero-wind ADM2-storm pairs for one year."""
    columns = [
        "STORM_ID",
        "ADM2_ID",
        "STORM_DIST_KM",
        "LOCAL_DATETIME_STORM_CLOSEST",
    ]
    frames = []
    for table in ["exposures", "zero_pairs"]:
        path = data_dir / STORM_TABLES[table] / f"{year}.parquet"
        if not path.exists():
            continue
        df = _read(path, columns)
        _require_columns(df, path, columns)
        frames.append(df)

    if not frames:
        return pd.DataFrame(columns=columns)
    return pd.concat(frames, ignore_index=True)


def _reset_precipitation_validation_output() -> None:
    """Remove the prior precipitation-validation output before a new run."""
    if DEFAULT_PRECIP_VALIDATION_DIR.exists():
        logging.info(
            "Removing previous precipitation validation output: %s",
            DEFAULT_PRECIP_VALIDATION_DIR,
        )
        shutil.rmtree(DEFAULT_PRECIP_VALIDATION_DIR)


def _write_precipitation_validation_readme(
    output_dir: Path,
    data_dir: Path,
    warn_only: bool,
    precip_radius_km: float,
    precip_days_before: int,
    precip_days_after: int,
    warning_precip_mm_sum_max_threshold: float,
    warning_files: list[tuple[str, float, int, bool]],
) -> None:
    """Document the generated precipitation validation outputs."""
    warning_file_summary = "\n".join(
        f"- `{filename}`: `{count}` offending storm(s) at a radius cutoff of "
        f"`{radius_km}` km{' (official warning check)' if is_official else ''}."
        for filename, radius_km, count, is_official in warning_files
    )
    warning_count_increases = [
        (previous, current)
        for previous, current in zip(warning_files, warning_files[1:])
        if current[2] > previous[2]
    ]
    warning_count_increase_note = ""
    if warning_count_increases:
        increase_details = "\n".join(
            f"- `{current[0]}` has `{current[2]}` warnings, compared with "
            f"`{previous[2]}` in `{previous[0]}`."
            for previous, current in warning_count_increases
        )
        warning_count_increase_note = f"""
## Why warning counts increased at a wider radius

The following wider-radius files contain more warnings than the preceding
radius:

{increase_details}

This can occur because a storm with no linked ADM2 at the smaller radius has a
missing `PRECIP_MM_SUM_MAX` and is not a warning. When the radius expands, that
storm can gain one or more ADM2s; it then appears as a warning if its maximum
`PRECIP_MM_SUM` is at or below the threshold. For storms already linked at both
radii, widening the radius cannot create a new warning because the maximum can
only stay the same or increase.
"""
    readme = f"""# Precipitation validation outputs

## Last run

- `--data-dir`: `{data_dir}`
- `--warn-only`: `{warn_only}`
- `--precip-radius-km`: `{precip_radius_km}`
- `--precip-days-before`: `{precip_days_before}`
- `--precip-days-after`: `{precip_days_after}`
- `--warning-precip-mm-sum-max-threshold`: `{warning_precip_mm_sum_max_threshold}`

## Warning-file results by radius

{warning_file_summary}
{warning_count_increase_note}

The validation combines `02_wind/exposures` and `02_wind/zero_pairs`. For each
storm-ADM2 pair at or within `precip_radius_km`, it sums `PRECIP_MM` over the
inclusive local-date range from `precip_days_before` days before through
`precip_days_after` days after `LOCAL_DATETIME_STORM_CLOSEST`.

Only storms whose `STORM_GENESIS_DATE_UTC` is at least
`{PRECIP_VALIDATION_MIN_STORM_AGE_DAYS}` days old when validation runs are
included. An ADM2-storm pair is excluded only when it has no recorded daily
`PRECIP_MM` values in the configured window. A pair with both missing and
recorded daily values uses the total of its recorded values. Storms for which
every nearby ADM2 has no recorded precipitation are excluded from this
validation rather than treated as zero precipitation.

## `storms/{{STORM_ID}}.csv`

There is one file per checked storm, with one row for each linked ADM2 within
the configured radius that has at least one recorded precipitation value in the
configured window.

| Column | Description |
| --- | --- |
| `STORM_ID` | IBTrACS storm identifier. |
| `STORM_NAME` | Human-readable storm name. |
| `ADM2_ID` | Linked ADM2 identifier. |
| `ADM2_NAME` | ADM2 name. |
| `WHO_ENTITY` | WHO country or territory entity for the ADM2. |
| `WHO_REGION` | WHO region for the ADM2. |
| `STORM_DIST_KM` | Minimum storm-track distance to the ADM2 centroid, in kilometers. |
| `LOCAL_DATETIME_STORM_CLOSEST` | Local datetime at which the storm was closest to the ADM2 centroid. |
| `precip_radius_km` | Radius used to link the ADM2 to the storm. |
| `precip_days_before` | Included local days before the closest-storm local date. |
| `precip_days_after` | Included local days after the closest-storm local date. |
| `PRECIP_MM_SUM` | Total daily local precipitation, in millimeters, over the inclusive configured window. |

## `summary.csv`

One row per checked storm. Storms without any ADM2 within the configured radius
have `ADM2_ID_UNIQUE_COUNT` of `0` and missing precipitation summary statistics.

| Column | Description |
| --- | --- |
| `STORM_ID` | IBTrACS storm identifier. |
| `STORM_NAME` | Human-readable storm name. |
| `precip_radius_km` | Radius used to link ADM2s to the storm. |
| `ADM2_ID_UNIQUE_COUNT` | Number of unique linked ADM2 IDs within the radius. |
| `precip_days_before` | Included local days before the closest-storm local date. |
| `precip_days_after` | Included local days after the closest-storm local date. |
| `PRECIP_MM_SUM_MEAN` | Mean `PRECIP_MM_SUM` across linked ADM2s, in millimeters. |
| `PRECIP_MM_SUM_MIN` | Minimum `PRECIP_MM_SUM` across linked ADM2s, in millimeters. |
| `PRECIP_MM_SUM_MAX` | Maximum `PRECIP_MM_SUM` across linked ADM2s, in millimeters. |

## `summary_warnings_*km.csv`

Five warning files are written at fifths of `precip_radius_km`. Their filenames
use the radius rounded to the nearest whole kilometer, while the precise cutoff
used is reported above. Each file has the same storm-level fields as
`summary.csv`, plus `warning_precip_mm_sum_max_threshold`, and contains only
storms whose `PRECIP_MM_SUM_MAX` is less than or equal to that threshold. Only
the file ending in `_OFFICIAL_WARNING_CHECK.csv`, which uses the configured
`precip_radius_km`, causes validation to fail unless `--warn-only` is used.

| Column | Description |
| --- | --- |
| `warning_precip_mm_sum_max_threshold` | Threshold supplied for this run, in millimeters. |
"""
    (output_dir / "README.md").write_text(readme, encoding="utf-8")


def _warning_radius_specs(precip_radius_km: float) -> list[tuple[float, str, bool]]:
    """Return five equally spaced warning radii and their output filenames."""
    specs = []
    for interval in range(1, 6):
        radius_km = precip_radius_km * interval / 5
        rounded_radius_km = round(radius_km)
        is_official = interval == 5
        suffix = "_OFFICIAL_WARNING_CHECK" if is_official else ""
        filename = f"summary_warnings_{rounded_radius_km}km{suffix}.csv"
        specs.append((radius_km, filename, is_official))
    if len({filename for _, filename, _ in specs}) != len(specs):
        raise ValidationError(
            "--precip-radius-km must yield five distinct whole-kilometer "
            "warning-file radii."
        )
    return specs


def _precipitation_summary(
    storms: pd.DataFrame,
    impacted: pd.DataFrame,
    precip_radius_km: float,
    precip_days_before: int,
    precip_days_after: int,
) -> pd.DataFrame:
    """Summarize linked ADM2 precipitation totals for a single storm radius."""
    summary_columns = [
        "STORM_ID",
        "STORM_NAME",
        "precip_radius_km",
        "ADM2_ID_UNIQUE_COUNT",
        "precip_days_before",
        "precip_days_after",
        "PRECIP_MM_SUM_MEAN",
        "PRECIP_MM_SUM_MIN",
        "PRECIP_MM_SUM_MAX",
    ]
    radius_impacted = impacted.loc[impacted["STORM_DIST_KM"] <= precip_radius_km]
    statistics = radius_impacted.groupby("STORM_ID", as_index=False).agg(
        ADM2_ID_UNIQUE_COUNT=("ADM2_ID", "nunique"),
        PRECIP_MM_SUM_MEAN=("PRECIP_MM_SUM", "mean"),
        PRECIP_MM_SUM_MIN=("PRECIP_MM_SUM", "min"),
        PRECIP_MM_SUM_MAX=("PRECIP_MM_SUM", "max"),
    )
    summary = storms.merge(statistics, on="STORM_ID", how="left", validate="one_to_one")
    summary["ADM2_ID_UNIQUE_COUNT"] = (
        summary["ADM2_ID_UNIQUE_COUNT"].fillna(0).astype(int)
    )
    summary["precip_radius_km"] = precip_radius_km
    summary["precip_days_before"] = precip_days_before
    summary["precip_days_after"] = precip_days_after
    return summary[summary_columns]


def _precipitation_sums(
    data_dir: Path,
    impacted: pd.DataFrame,
) -> pd.DataFrame:
    """Sum daily local precipitation across each impacted ADM2's date window."""
    keys = ["STORM_ID", "ADM2_ID"]
    if impacted.empty:
        return pd.DataFrame(columns=[*keys, "PRECIP_MM_SUM"])

    precipitation_frames = []
    available_years = {
        _year_from_path(path) for path in _year_files(data_dir / "04_precip")
    }
    if not available_years:
        raise ValidationError(
            f"Missing precipitation files under {data_dir / '04_precip'}"
        )
    first_year = impacted["PRECIP_WINDOW_START"].dt.year.min()
    last_year = impacted["PRECIP_WINDOW_END"].dt.year.max()
    for year in range(first_year, last_year + 1):
        active = impacted.loc[
            (impacted["PRECIP_WINDOW_START"].dt.year <= year)
            & (impacted["PRECIP_WINDOW_END"].dt.year >= year)
        ]
        if active.empty:
            continue

        path = data_dir / "04_precip" / f"{year}.parquet"
        if not path.exists():
            if min(available_years) <= year <= max(available_years):
                raise ValidationError(f"Missing required file: {path}")
            logging.warning(
                "No precipitation file for %d, outside available range %d-%d; "
                "using available dates in the precipitation window.",
                year,
                min(available_years),
                max(available_years),
            )
            continue
        precip = pd.read_parquet(
            path,
            columns=["ADM2_ID", "LOCAL_DATE", "PRECIP_MM"],
            filters=[
                ("ADM2_ID", "in", active["ADM2_ID"].astype(str).unique().tolist())
            ],
        )
        _require_columns(precip, path, ["ADM2_ID", "LOCAL_DATE", "PRECIP_MM"])
        precip["ADM2_ID"] = precip["ADM2_ID"].astype(str)
        precip["LOCAL_DATE"] = pd.to_datetime(precip["LOCAL_DATE"], errors="coerce")
        precipitation_frames.append(precip)

    if not precipitation_frames:
        return pd.DataFrame(columns=[*keys, "PRECIP_MM_SUM"])

    precipitation = pd.concat(precipitation_frames, ignore_index=True)
    joined = precipitation.merge(
        impacted[[*keys, "PRECIP_WINDOW_START", "PRECIP_WINDOW_END"]],
        on="ADM2_ID",
        how="inner",
    )
    in_window = joined.loc[
        joined["LOCAL_DATE"].between(
            joined["PRECIP_WINDOW_START"], joined["PRECIP_WINDOW_END"]
        )
    ]
    return (
        in_window.groupby(keys, as_index=False)["PRECIP_MM"]
        .sum(min_count=1)
        .rename(columns={"PRECIP_MM": "PRECIP_MM_SUM"})
    )


def check_precipitation_totals(
    data_dir: Path,
    warn_only: bool,
    precip_radius_km: float,
    precip_days_before: int,
    precip_days_after: int,
    warning_precip_mm_sum_max_threshold: float,
) -> None:
    """Generate storm-level precipitation validation outputs from final data."""
    warning_specs = _warning_radius_specs(precip_radius_km)
    output_parent = DEFAULT_PRECIP_VALIDATION_DIR.parent
    output_parent.mkdir(parents=True, exist_ok=True)
    output_dir = Path(tempfile.mkdtemp(prefix=".04_precip-", dir=output_parent))
    storms_dir = output_dir / "storms"
    storms_dir.mkdir()

    output_columns = [
        "STORM_ID",
        "STORM_NAME",
        "ADM2_ID",
        "ADM2_NAME",
        "WHO_ENTITY",
        "WHO_REGION",
        "STORM_DIST_KM",
        "LOCAL_DATETIME_STORM_CLOSEST",
        "precip_radius_km",
        "precip_days_before",
        "precip_days_after",
        "PRECIP_MM_SUM",
    ]
    summary_columns = [
        "STORM_ID",
        "STORM_NAME",
        "precip_radius_km",
        "ADM2_ID_UNIQUE_COUNT",
        "precip_days_before",
        "precip_days_after",
        "PRECIP_MM_SUM_MEAN",
        "PRECIP_MM_SUM_MIN",
        "PRECIP_MM_SUM_MAX",
    ]

    try:
        adm2_path = data_dir / "metadata" / "adm2.parquet"
        adm2 = _read(adm2_path, ["ADM2_ID", "ADM2_NAME", "WHO_ENTITY", "WHO_REGION"])
        _require_columns(
            adm2, adm2_path, ["ADM2_ID", "ADM2_NAME", "WHO_ENTITY", "WHO_REGION"]
        )
        adm2["ADM2_ID"] = adm2["ADM2_ID"].astype(str)

        summary_frames = []
        warning_summary_frames = [[] for _ in warning_specs]
        validation_cutoff = pd.Timestamp.now(tz="UTC").normalize() - pd.Timedelta(
            days=PRECIP_VALIDATION_MIN_STORM_AGE_DAYS
        )
        for metadata_path in _year_files(data_dir / STORM_TABLES["storm_metadata"]):
            year = _year_from_path(metadata_path)
            storms = _read(
                metadata_path,
                ["STORM_ID", "STORM_NAME", "STORM_GENESIS_DATE_UTC"],
            )
            _require_columns(
                storms,
                metadata_path,
                ["STORM_ID", "STORM_NAME", "STORM_GENESIS_DATE_UTC"],
            )
            storms["STORM_ID"] = storms["STORM_ID"].astype(str)
            if storms["STORM_ID"].duplicated().any():
                raise ValidationError(f"Duplicate STORM_ID values in {metadata_path}")
            genesis_dates = pd.to_datetime(
                storms["STORM_GENESIS_DATE_UTC"], errors="coerce", utc=True
            )
            storms = storms.loc[genesis_dates <= validation_cutoff].copy()

            pairs = _storm_pair_rows(data_dir, year)
            pairs["STORM_ID"] = pairs["STORM_ID"].astype(str)
            pairs["ADM2_ID"] = pairs["ADM2_ID"].astype(str)
            pairs["STORM_DIST_KM"] = pd.to_numeric(
                pairs["STORM_DIST_KM"], errors="coerce"
            )
            impacted = pairs.loc[pairs["STORM_DIST_KM"] <= precip_radius_km].copy()
            impacted = impacted.merge(
                storms, on="STORM_ID", how="inner", validate="many_to_one"
            )

            if not impacted.empty:
                if impacted.duplicated(["STORM_ID", "ADM2_ID"]).any():
                    raise ValidationError(
                        f"Duplicate ADM2_ID/STORM_ID pairs within precipitation radius in {year}"
                    )
                impacted["LOCAL_DATE_STORM_CLOSEST"] = pd.to_datetime(
                    impacted["LOCAL_DATETIME_STORM_CLOSEST"].astype(str).str[:10],
                    errors="coerce",
                )
                if impacted["LOCAL_DATE_STORM_CLOSEST"].isna().any():
                    raise ValidationError(
                        f"Invalid LOCAL_DATETIME_STORM_CLOSEST values in {year} precipitation inputs"
                    )
                impacted["PRECIP_WINDOW_START"] = impacted[
                    "LOCAL_DATE_STORM_CLOSEST"
                ] - pd.Timedelta(days=precip_days_before)
                impacted["PRECIP_WINDOW_END"] = impacted[
                    "LOCAL_DATE_STORM_CLOSEST"
                ] + pd.Timedelta(days=precip_days_after)
                precip_sums = _precipitation_sums(data_dir, impacted)
                impacted = impacted.merge(
                    precip_sums,
                    on=["STORM_ID", "ADM2_ID"],
                    how="left",
                    validate="one_to_one",
                )
                storms_with_precip = set(
                    impacted.loc[impacted["PRECIP_MM_SUM"].notna(), "STORM_ID"]
                )
                storms_with_only_missing_precip = (
                    set(impacted["STORM_ID"]) - storms_with_precip
                )
                storms = storms.loc[
                    ~storms["STORM_ID"].isin(storms_with_only_missing_precip)
                ].copy()
                impacted = impacted.loc[impacted["PRECIP_MM_SUM"].notna()].copy()
                impacted = impacted.merge(
                    adm2, on="ADM2_ID", how="left", validate="many_to_one"
                )
            else:
                impacted = pd.DataFrame(columns=output_columns)

            if not impacted.empty:
                impacted["precip_radius_km"] = precip_radius_km
                impacted["precip_days_before"] = precip_days_before
                impacted["precip_days_after"] = precip_days_after
                impacted = impacted[output_columns]

            for storm_id in storms["STORM_ID"]:
                storm_output = impacted.loc[
                    impacted["STORM_ID"] == storm_id, output_columns
                ]
                storm_output.to_csv(storms_dir / f"{storm_id}.csv", index=False)

            summary_frames.append(
                _precipitation_summary(
                    storms,
                    impacted,
                    precip_radius_km,
                    precip_days_before,
                    precip_days_after,
                )
            )
            for index, (radius_km, _, _) in enumerate(warning_specs):
                warning_summary_frames[index].append(
                    _precipitation_summary(
                        storms,
                        impacted,
                        radius_km,
                        precip_days_before,
                        precip_days_after,
                    )
                )

        summary = (
            pd.concat(summary_frames, ignore_index=True)
            if summary_frames
            else pd.DataFrame(columns=summary_columns)
        )
        summary = summary[summary_columns]
        summary.to_csv(output_dir / "summary.csv", index=False)

        warning_files = []
        official_summary_warnings = pd.DataFrame()
        official_warning_filename = ""
        for index, (radius_km, filename, is_official) in enumerate(warning_specs):
            radius_summary = (
                pd.concat(warning_summary_frames[index], ignore_index=True)
                if warning_summary_frames[index]
                else pd.DataFrame(columns=summary_columns)
            )
            radius_summary = radius_summary[summary_columns]
            summary_warnings = radius_summary.loc[
                radius_summary["PRECIP_MM_SUM_MAX"]
                <= warning_precip_mm_sum_max_threshold
            ].copy()
            summary_warnings["warning_precip_mm_sum_max_threshold"] = (
                warning_precip_mm_sum_max_threshold
            )
            summary_warnings.to_csv(output_dir / filename, index=False)
            warning_files.append(
                (filename, radius_km, len(summary_warnings), is_official)
            )
            if is_official:
                official_summary_warnings = summary_warnings
                official_warning_filename = filename

        _write_precipitation_validation_readme(
            output_dir,
            data_dir,
            warn_only,
            precip_radius_km,
            precip_days_before,
            precip_days_after,
            warning_precip_mm_sum_max_threshold,
            warning_files,
        )
        output_dir.replace(DEFAULT_PRECIP_VALIDATION_DIR)
    except Exception:
        shutil.rmtree(output_dir, ignore_errors=True)
        raise

    logging.info(
        "Wrote precipitation validation for %d storms to %s",
        len(summary),
        DEFAULT_PRECIP_VALIDATION_DIR,
    )
    if not official_summary_warnings.empty:
        raise ValidationError(
            f"{len(official_summary_warnings)} storm(s) have PRECIP_MM_SUM_MAX at or below "
            f"{warning_precip_mm_sum_max_threshold}; see "
            f"{DEFAULT_PRECIP_VALIDATION_DIR / official_warning_filename}"
        )


CHECKS: list[tuple[str, Callable[[Path], None]]] = [
    ("1 storm IDs unique to one yearly file", check_storm_ids_unique_by_year),
    ("2 storm genesis year matches file year", check_genesis_year_matches_file),
    ("3 storm-keyed IDs exist in same-year metadata", check_storm_ids_have_metadata),
    (
        "4 excluded storm IDs are absent from storm metadata",
        check_excluded_storms_absent_from_metadata,
    ),
    ("5 exposures and zero-pairs are disjoint", check_exposures_zero_pairs_disjoint),
    ("6 ADM2_ID values exist in metadata/adm2.parquet", check_adm2_ids_exist),
    ("7 geometry ADM2_ID sets match adm2 metadata", check_geometry_adm2_sets),
    (
        "8 LOCAL_DATETIME_STORM_CLOSEST non-null strict ISO",
        check_local_datetime_contract,
    ),
    ("9 local closest date within +/-60 days of genesis", check_local_date_sane_window),
    ("10 flood end date is not before start date", check_flood_dates),
    ("11 storm track coordinate bounds", check_track_coordinates),
    ("12 simplified geometry valid and complete", check_simplified_geometry_valid),
]


def main() -> int:
    init_logging("05")
    args = _parse_args()
    _reset_precipitation_validation_output()
    if args.precip_radius_km < 0:
        logging.error("--precip-radius-km must be non-negative.")
        return 1
    if args.precip_days_before < 0 or args.precip_days_after < 0:
        logging.error(
            "--precip-days-before and --precip-days-after must be non-negative."
        )
        return 1
    data_dir = args.data_dir.resolve()
    if not data_dir.exists():
        logging.error("Data directory does not exist: %s", data_dir)
        return 0 if args.warn_only else 1

    failures = []
    logging.info("Starting full-dataset QA validation under %s", data_dir)
    checks = [
        *CHECKS,
        (
            "13 precipitation totals around nearby storms",
            lambda directory: check_precipitation_totals(
                directory,
                args.warn_only,
                args.precip_radius_km,
                args.precip_days_before,
                args.precip_days_after,
                args.warning_precip_mm_sum_max_threshold,
            ),
        ),
    ]
    for index, (label, check) in enumerate(checks, start=1):
        logging.info("Running QA check %d/%d: %s", index, len(checks), label)
        try:
            check(data_dir)
        except Exception as exc:
            failures.append((label, exc))
            if args.warn_only:
                logging.warning("QA check FAILED: %s - %s", label, exc)
            else:
                logging.error("QA check FAILED: %s - %s", label, exc)
        else:
            logging.info("QA check PASSED: %s", label)

    if failures:
        logging.error("%d QA check(s) failed.", len(failures))
        if args.warn_only:
            logging.warning("--warn-only passed; exiting zero despite QA failures.")
            return 0
        return 1

    logging.info("All QA checks passed.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
