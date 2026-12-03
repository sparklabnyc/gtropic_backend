"""
k_download_era5_backup.py
ERA5 backup precipitation for the ADM2s that ERA5-Land never covers.

Reads the masked ADM2s and their nearest ERA5 0.25 deg cell from
data/intermediate/04_precip/era5land_mask/masked_adm2.csv, downloads an
hourly total_precipitation point series per unique cell from the CDS
'reanalysis-era5-single-levels-timeseries' dataset, and writes
  data/intermediate/04_precip/era5_backup_hourly/YYYY.parquet
with the same columns as g_hourly_precip_data_per_year (shapeID,
hour_0_mm ... hour_23_mm, date), one row per masked ADM2 per UTC date.

ERA5 tp is already a 1-hour accumulation ending at valid_time (unlike
ERA5-Land, which f de-accumulates), so it is used as is. hour_H of date D
holds the accumulation ending at D H:00 UTC, the same convention f uses.

This output is ERA5 only; h_finalize_precip_data.py merges it with the
ERA5-Land hourly parquets.
"""

import argparse
import logging
import re
import sys
import zipfile
from datetime import date, timedelta
from pathlib import Path

import pandas as pd

from helpers.utils import ROOT_DIR, init_logging  # noqa: E402

# Constants --------------------------------------------------------------------
DATASET = "reanalysis-era5-single-levels-timeseries"
FIRST_DATE = date(1980, 1, 1)
NEGATIVE_WARN_MM = -0.05

PRECIP_INT_DIR = ROOT_DIR / "data" / "intermediate" / "04_precip"
MASKED_CSV = PRECIP_INT_DIR / "era5land_mask" / "masked_adm2.csv"
OUTPUT_DIR = PRECIP_INT_DIR / "era5_backup_hourly"
RAW_DIR = ROOT_DIR / "data" / "raw" / "era5_backup"  # cell_<key>/<start>_<end>.nc
ERA5_LAND_TRACKER = ROOT_DIR / "data" / "raw" / "era5_precip" / "latest_downloaded.txt"

HOUR_COLUMNS = [f"hour_{hour}_mm" for hour in range(24)]
OUTPUT_COLUMNS = ["shapeID", *HOUR_COLUMNS, "date"]

init_logging("4k")


# Helpers ----------------------------------------------------------------------
def cell_key(lat: float, lon: float) -> str:
    return f"{lat:+07.2f}_{lon:+08.2f}"


def is_no_data_error(exc: Exception) -> bool:
    """True when CDS rejects a range because none of it is published yet.

    Unlike a partial range (which CDS truncates), a range entirely beyond the
    latest available hour fails the job with HTTP 400 'No data found'. That is
    the normal lag state, not a download failure.
    """
    response = getattr(exc, "response", None)
    return getattr(response, "status_code", None) == 400 and "No data found" in str(exc)


def load_cells() -> pd.DataFrame:
    if not MASKED_CSV.exists():
        logging.error(f"{MASKED_CSV} not found; run i_derive_era5land_mask.R first")
        sys.exit(1)
    masked = pd.read_csv(MASKED_CSV, dtype={"ADM2_ID": str})
    masked["CELL"] = [
        cell_key(lat, lon) for lat, lon in zip(masked["ERA5_CELL_LAT"], masked["ERA5_CELL_LON"])
    ]
    return masked[["ADM2_ID", "CELL", "ERA5_CELL_LAT", "ERA5_CELL_LON"]]


def default_end_date() -> date:
    """Stay in step with ERA5-Land: stop where its downloads stop."""
    if ERA5_LAND_TRACKER.exists():
        return date.fromisoformat(ERA5_LAND_TRACKER.read_text().strip())
    return date.today() - timedelta(days=6)


def chunk_files(key: str) -> list[tuple[date, date, Path]]:
    """Downloaded files of one cell as (start, end, path), named <start>_<end>.nc."""
    out = []
    for path in sorted((RAW_DIR / f"cell_{key}").glob("*_*.nc")):
        start, end = (date.fromisoformat(x) for x in path.stem.split("_"))
        out.append((start, end, path))
    return out


def download(client, lat: float, lon: float, start: date, end: date, cell_dir: Path) -> date | None:
    """One point series per request (1980-present is ~2 min, ~5 MB); CDS returns a zip.

    Saved as <start>_<last complete day returned>.nc, not the requested end:
    days CDS has not published yet are asked for again next run. Returns that
    day, or None if no complete new day came back.
    """
    import xarray as xr

    cell_dir.mkdir(parents=True, exist_ok=True)
    raw = cell_dir / f"{start}_{end}.zip"
    tmp = cell_dir / f"{start}_{end}.nc.tmp"
    client.retrieve(
        DATASET,
        {
            "variable": ["total_precipitation"],
            "location": {"latitude": lat, "longitude": lon},
            "date": [f"{start}/{end}"],
            "data_format": "netcdf",
        },
        str(raw),
    )
    with zipfile.ZipFile(raw) as z:
        tmp.write_bytes(z.read(z.namelist()[0]))
    raw.unlink()

    with xr.open_dataset(tmp) as ds:
        times = pd.to_datetime(ds["valid_time"].values)
    # A day is complete once its 23:00 hour is in; a partial tail day is re-fetched.
    last = (times.max() + pd.Timedelta(hours=1)).date() - timedelta(days=1) if len(times) else None
    if last is None or last < start:
        tmp.unlink()
        return None
    tmp.replace(cell_dir / f"{start}_{last}.nc")
    return last


def download_cells(cells: pd.DataFrame, start: date, end: date) -> set[int]:
    """Download what each cell is missing in [start, end]; return touched years."""
    import cdsapi

    client = cdsapi.Client(quiet=True, progress=False)  # retries HTTP errors itself
    touched: set[int] = set()
    failed: list[str] = []

    unique = cells.drop_duplicates("CELL").sort_values("CELL")
    logging.info(f"{len(unique)} unique ERA5 cell(s), target range {start} to {end}")
    for row in unique.itertuples():
        have = max((e for _, e, _ in chunk_files(row.CELL)), default=None)
        cell_start = max(start, have + timedelta(days=1)) if have else start
        if cell_start > end:
            continue
        try:
            last = download(
                client, row.ERA5_CELL_LAT, row.ERA5_CELL_LON, cell_start, end,
                RAW_DIR / f"cell_{row.CELL}",
            )
            if last is None:
                logging.warning(f"  * cell {row.CELL}: CDS has no complete day from {cell_start} yet")
                continue
            touched.update(range(cell_start.year, last.year + 1))
            if last < end:
                logging.warning(f"  * cell {row.CELL}: CDS only has data to {last} (asked {end})")
            logging.info(f"  * cell {row.CELL}: {cell_start} to {last}")
        except Exception as exc:  # noqa: BLE001
            if is_no_data_error(exc):
                logging.warning(
                    f"  * cell {row.CELL}: CDS has no data for {cell_start} to {end} yet"
                )
                continue
            logging.error(f"  * cell {row.CELL} failed: {exc}")
            failed.append(row.CELL)

    if failed:
        logging.error(f"{len(failed)} cell(s) failed: {', '.join(failed)}")
        sys.exit(1)
    return touched


def read_cell_year(key: str, lat: float, lon: float, year: int) -> pd.Series:
    """One cell's hours within one UTC year, in mm, indexed by valid_time."""
    import xarray as xr

    parts = []
    for a, b, path in chunk_files(key):
        if not a.year <= year <= b.year:
            continue
        with xr.open_dataset(path) as ds:
            got_lat, got_lon = float(ds["latitude"]), float(ds["longitude"])
            if abs(got_lat - lat) > 1e-3 or abs(((got_lon - lon + 180) % 360) - 180) > 1e-3:
                logging.warning(
                    f"  * cell {key}: CDS returned ({got_lat}, {got_lon}) for ({lat}, {lon})"
                )
            tp = ds["tp"].to_series()
            parts.append(tp[tp.index.year == year])

    if not parts:
        return pd.Series(dtype="float64")
    s = pd.concat(parts)
    s = s[~s.index.duplicated(keep="last")].sort_index() * 1000.0
    if (s < NEGATIVE_WARN_MM).any():
        logging.warning(f"  * cell {key}: {(s < NEGATIVE_WARN_MM).sum()} hour(s) below 0; clipping")
    return s.clip(lower=0)


def build_year(year: int, cells: pd.DataFrame) -> None:
    frames = []
    for row in cells.drop_duplicates("CELL").itertuples():
        s = read_cell_year(row.CELL, row.ERA5_CELL_LAT, row.ERA5_CELL_LON, year)
        if s.empty:
            continue
        wide = (
            pd.DataFrame({"date": s.index.date, "hour": s.index.hour, "mm": s.to_numpy()})
            .pivot(index="date", columns="hour", values="mm")
            .reindex(columns=range(24))
        )
        wide.columns = HOUR_COLUMNS
        frames.append(wide.reset_index().assign(CELL=row.CELL))

    if not frames:
        logging.warning(f"  * {year}: no ERA5 backup data downloaded; skipping")
        return

    by_cell = pd.concat(frames, ignore_index=True)
    out = (
        cells[["ADM2_ID", "CELL"]]
        .merge(by_cell, on="CELL", how="inner")
        .rename(columns={"ADM2_ID": "shapeID"})
        .sort_values(["date", "shapeID"])[OUTPUT_COLUMNS]
    )

    OUTPUT_DIR.mkdir(parents=True, exist_ok=True)
    output_path = OUTPUT_DIR / f"{year}.parquet"
    tmp_path = output_path.with_name(f".{output_path.name}.tmp")
    out.to_parquet(tmp_path, compression="gzip", index=False)
    tmp_path.replace(output_path)
    logging.info(
        f"  * {year}: wrote {len(out)} row(s) for {out['shapeID'].nunique()} ADM2(s)"
    )


def parse_year_range(s: str) -> list[int]:
    m = re.fullmatch(r"\s*(\d{4})\s*-\s*(\d{4})\s*", s)
    if not m:
        raise argparse.ArgumentTypeError(f"Expected YYYY-YYYY, got: {s!r}")
    return list(range(int(m.group(1)), int(m.group(2)) + 1))


# Entry point ------------------------------------------------------------------
def main() -> None:
    parser = argparse.ArgumentParser(
        description="Download ERA5 backup precip for masked ADM2s and write hourly parquets."
    )
    parser.add_argument("--start-date", type=date.fromisoformat, default=FIRST_DATE)
    parser.add_argument(
        "--end-date",
        type=date.fromisoformat,
        default=None,
        help="Default: the ERA5-Land download tracker date.",
    )
    parser.add_argument(
        "--years",
        type=parse_year_range,
        default=None,
        metavar="YYYY-YYYY",
        help="Also (re)build these years' parquets, even without new downloads.",
    )
    args = parser.parse_args()
    end = args.end_date or default_end_date()

    if args.start_date > end:
        logging.error("start-date must be on or before end-date")
        sys.exit(1)

    cells = load_cells()
    touched = download_cells(cells, args.start_date, end)

    years = touched | set(args.years or [])
    years |= {
        y
        for y in range(args.start_date.year, end.year + 1)
        if not (OUTPUT_DIR / f"{y}.parquet").exists()
    }
    if not years:
        logging.info("ERA5 backup parquets are up to date")
        return

    logging.info(f"Building {len(years)} ERA5 backup year parquet(s)")
    for year in sorted(years):
        build_year(year, cells)


if __name__ == "__main__":
    main()
