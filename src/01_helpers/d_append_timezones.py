"""
d_append_timezones.py
Appends IANA timezones to ADM2 population centroid parquet files.

For each YYYY.parquet in data/intermediate/01_pop_data/c_pop_centroids, the
script infers the timezone at each population-weighted centroid and writes:
  data/final/01_pop/YYYY.parquet

Output columns:
  ADM2_ID, POP, POP_CENTROID_LON, POP_CENTROID_LAT, TIMEZONE
"""

import argparse
import logging
import re
import sys
from pathlib import Path
from typing import Any

import pandas as pd

_SRC_DIR = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(_SRC_DIR))

from utils import ROOT_DIR, init_logging  # noqa: E402

# Paths ------------------------------------------------------------------------
INT_DIR = ROOT_DIR / "data" / "intermediate"
FINAL_DIR = ROOT_DIR / "data" / "final"

POP_CENTROID_DIR = INT_DIR / "01_pop_data" / "c_pop_centroids"
OUTPUT_DIR = FINAL_DIR / "01_pop"

USE_CLOSEST_TIMEZONE_FALLBACK = False

REQUIRED_COLUMNS = [
    "ADM2_ID",
    "POP",
    "POP_CENTROID_LON",
    "POP_CENTROID_LAT",
]
OUTPUT_COLUMNS = REQUIRED_COLUMNS + ["TIMEZONE"]

# Logging ----------------------------------------------------------------------
init_logging("1d")


# Helpers ----------------------------------------------------------------------
def parse_year_range(s: str) -> list[int]:
    m = re.fullmatch(r"\s*(\d{4})\s*-\s*(\d{4})\s*", s)
    if not m:
        raise argparse.ArgumentTypeError(f"Expected YYYY-YYYY, got: {s!r}")
    a, b = int(m.group(1)), int(m.group(2))
    if a > b:
        raise argparse.ArgumentTypeError(f"Empty range: {s!r}")
    return list(range(a, b + 1))


def discover_years(directory: Path) -> list[int]:
    years = []
    if not directory.exists():
        logging.warning(f"Input directory does not exist: {directory}")
        return years

    for path in sorted(directory.glob("*.parquet")):
        m = re.fullmatch(r"(\d{4})", path.stem)
        if m:
            years.append(int(m.group(1)))
    return years


def check_required_columns(df: pd.DataFrame, columns: list[str], path: Path) -> None:
    missing = [col for col in columns if col not in df.columns]
    if missing:
        raise ValueError(f"{path} missing required columns: {missing}")


def timezone_at(
    finder: Any,
    lon: float,
    lat: float,
    use_closest_timezone_fallback: bool,
) -> str | None:
    if pd.isna(lon) or pd.isna(lat):
        return None

    lon = float(lon)
    lat = float(lat)
    tz = finder.timezone_at(lng=lon, lat=lat)

    if tz is None and use_closest_timezone_fallback:
        closest_timezone_at = getattr(finder, "closest_timezone_at", None)
        if closest_timezone_at is None:
            logging.warning(
                "timezonefinder does not expose closest_timezone_at; "
                "closest-timezone fallback is disabled for this run."
            )
        else:
            tz = closest_timezone_at(lng=lon, lat=lat)

    return tz


def load_timezone_finder() -> Any:
    try:
        from timezonefinder import TimezoneFinder
    except ImportError as exc:  # pragma: no cover - depends on local environment
        raise ImportError(
            "timezonefinder is required. Install dependencies from "
            "requirements.in/requirements.txt."
        ) from exc

    return TimezoneFinder(in_memory=True)


def append_timezones(
    year: int,
    finder: Any,
    use_closest_timezone_fallback: bool,
    overwrite: bool,
) -> Path:
    input_path = POP_CENTROID_DIR / f"{year}.parquet"
    output_path = OUTPUT_DIR / f"{year}.parquet"

    if output_path.exists() and not overwrite:
        logging.info(f"Skipping {output_path.name}; output already exists")
        return output_path

    logging.info(f"Appending timezones for {year}...")
    df = pd.read_parquet(input_path)
    check_required_columns(df, REQUIRED_COLUMNS, input_path)

    duplicate_mask = df["ADM2_ID"].duplicated(keep="first")
    if duplicate_mask.any():
        logging.warning(
            f"  * {input_path.name}: dropping {duplicate_mask.sum()} duplicate "
            "ADM2_ID row(s)"
        )
        df = df.loc[~duplicate_mask].copy()

    timezone_names = []
    for row in df.itertuples(index=False):
        try:
            tz_name = timezone_at(
                finder,
                row.POP_CENTROID_LON,
                row.POP_CENTROID_LAT,
                use_closest_timezone_fallback,
            )
        except (TypeError, ValueError, OverflowError) as exc:
            logging.warning(
                f"  * {input_path.name}: invalid centroid coordinates for "
                f"ADM2_ID={row.ADM2_ID}: {exc}"
            )
            tz_name = None
        timezone_names.append(tz_name)

    out = df.copy()
    out["TIMEZONE"] = timezone_names

    missing_tz = out["TIMEZONE"].isna()
    if missing_tz.any():
        sample = ", ".join(out.loc[missing_tz, "ADM2_ID"].head(5).astype(str))
        logging.warning(
            f"  * {input_path.name}: no timezone found for "
            f"{missing_tz.sum()} ADM2_ID(s); sample: {sample}"
        )

    OUTPUT_DIR.mkdir(parents=True, exist_ok=True)
    out[OUTPUT_COLUMNS].to_parquet(output_path, compression="gzip")
    logging.info(f"  * Wrote {output_path}")
    return output_path


# Entry point ------------------------------------------------------------------
def main() -> None:
    parser = argparse.ArgumentParser(
        description="Append timezone names to population centroid parquet files."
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
    parser.add_argument(
        "--use-closest-timezone-fallback",
        action="store_true",
        default=USE_CLOSEST_TIMEZONE_FALLBACK,
        help="Use timezonefinder.closest_timezone_at when timezone_at returns no match.",
    )
    args = parser.parse_args()

    years = args.years if args.years is not None else discover_years(POP_CENTROID_DIR)
    if not years:
        logging.error("No years to process.")
        sys.exit(1)

    done_set = {year for year in years if (OUTPUT_DIR / f"{year}.parquet").exists()}
    pending = (
        years if args.overwrite else [year for year in years if year not in done_set]
    )

    logging.info(f"{len(done_set)}/{len(years)} output files already exist")
    logging.info(f"{len(pending)} years to generate")

    if not pending:
        return

    logging.info(
        f"Using closest_timezone_at fallback: {args.use_closest_timezone_fallback}"
    )
    finder = load_timezone_finder()

    for year in pending:
        append_timezones(
            year, finder, args.use_closest_timezone_fallback, args.overwrite
        )


if __name__ == "__main__":
    main()
