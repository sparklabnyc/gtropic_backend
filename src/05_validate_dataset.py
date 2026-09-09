"""Validate finalized G-TROPIC dataset invariants before Dataverse upload."""

from __future__ import annotations

import argparse
import logging
import re
import sys
from collections.abc import Callable
from pathlib import Path

import geopandas as gpd
import pyarrow.parquet as pq
import pandas as pd

from helpers.utils import ROOT_DIR, init_logging


DEFAULT_DATA_DIR = ROOT_DIR / "data" / "final"
LOCAL_DATETIME_RE = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}[+-]\d{2}:\d{2}$")
YEAR_FILE_RE = re.compile(r"^(\d{4})\.parquet$")
STORM_TABLES = {
    "exposures": Path("02_wind/exposures"),
    "zero_pairs": Path("02_wind/zero_pairs"),
    "storm_metadata": Path("02_wind/storm_metadata"),
    "storm_tracks": Path("02_wind/storm_tracks"),
}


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


CHECKS: list[tuple[str, Callable[[Path], None]]] = [
    ("1 storm IDs unique to one yearly file", check_storm_ids_unique_by_year),
    ("2 storm genesis year matches file year", check_genesis_year_matches_file),
    ("3 storm-keyed IDs exist in same-year metadata", check_storm_ids_have_metadata),
    ("4 exposures and zero-pairs are disjoint", check_exposures_zero_pairs_disjoint),
    ("5 ADM2_ID values exist in metadata/adm2.parquet", check_adm2_ids_exist),
    ("6 geometry ADM2_ID sets match adm2 metadata", check_geometry_adm2_sets),
    (
        "7 LOCAL_DATETIME_STORM_CLOSEST non-null strict ISO",
        check_local_datetime_contract,
    ),
    ("8 local closest date within +/-60 days of genesis", check_local_date_sane_window),
    ("9 flood end date is not before start date", check_flood_dates),
    ("10 storm track coordinate bounds", check_track_coordinates),
    ("11 simplified geometry valid and complete", check_simplified_geometry_valid),
]


def main() -> int:
    init_logging("05")
    args = _parse_args()
    data_dir = args.data_dir.resolve()
    if not data_dir.exists():
        logging.error("Data directory does not exist: %s", data_dir)
        return 0 if args.warn_only else 1

    failures = []
    logging.info("Starting full-dataset QA validation under %s", data_dir)
    for index, (label, check) in enumerate(CHECKS, start=1):
        logging.info("Running QA check %d/%d: %s", index, len(CHECKS), label)
        try:
            check(data_dir)
        except Exception as exc:
            failures.append((label, exc))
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
