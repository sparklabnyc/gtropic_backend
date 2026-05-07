import argparse
import sys
from datetime import date, timedelta
from pathlib import Path

import cdsapi
import xarray as xr

# Constants --------------------------------------------------------------------
_VARIABLE   = "total_precipitation"
_DNAME      = "p"
_TIME_SLOTS = ["00:00", "03:00", "06:00", "09:00", "12:00", "15:00", "18:00", "21:00"]

_SCRIPT_DIR   = Path(__file__).resolve().parent
_PROJECT_ROOT = _SCRIPT_DIR.parent
_DATA_DIR     = _PROJECT_ROOT / "data" / "raw" / "era5_precip"
_TRACKER_FILE = _DATA_DIR / "latest_downloaded.txt"

# Helper fns -------------------------------------------------------------------
def _date_range(start: date, end: date) -> list[date]:
    return [start + timedelta(days=i) for i in range((end - start).days + 1)]


def _nc_path(current_date: date) -> Path:
    return (
        _DATA_DIR
        / str(current_date.year)
        / f"era5_{_DNAME}_daily_{current_date}.nc"
    )


def _all_hours_present(path: Path) -> bool:
    requested = {int(t.split(":")[0]) for t in _TIME_SLOTS}
    ds = xr.open_dataset(path)
    returned = set(ds.valid_time.dt.hour.values)
    ds.close()
    return requested == returned


def _download_day(client: cdsapi.Client, current_date: date) -> None:
    target = _nc_path(current_date)
    if target.exists():
        return

    target.parent.mkdir(parents=True, exist_ok=True)

    client.retrieve(
        "reanalysis-era5-land",
        {
            "variable":         _VARIABLE,
            "year":             str(current_date.year),
            "month":            f"{current_date.month:02d}",
            "day":              f"{current_date.day:02d}",
            "time":             _TIME_SLOTS,
            "data_format":      "netcdf",
            "download_format":  "unarchived",
        },
        str(target),
    )

    if not _all_hours_present(target):
        target.unlink()
        raise RuntimeError(f"Downloaded file for {current_date} is missing time slots")


def _update_tracker(current_date: date) -> None:
    if _TRACKER_FILE.exists():
        prev = date.fromisoformat(_TRACKER_FILE.read_text().strip())
        if current_date <= prev:
            return
    _TRACKER_FILE.write_text(str(current_date))


# Argument parsing -------------------------------------------------------------
def _parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description=(
            "Download ERA5-Land total precipitation NetCDF files via the CDS API. "
            "Files are written to data/raw/era5_precip/<year>/era5_p_daily_<date>.nc."
        )
    )
    parser.add_argument(
        "start_date",
        type=date.fromisoformat,
        metavar="YYYY-MM-DD",
        help="First date to download (inclusive).",
    )
    parser.add_argument(
        "end_date",
        type=date.fromisoformat,
        metavar="YYYY-MM-DD",
        help="Last date to download (inclusive).",
    )
    return parser.parse_args()


# Main -------------------------------------------------------------------------
if __name__ == "__main__":
    args = _parse_args()

    if args.start_date > args.end_date:
        print("start_date must be on or before end_date", file=sys.stderr)
        sys.exit(1)

    client = cdsapi.Client()
    failed: list[date] = []

    for d in _date_range(args.start_date, args.end_date):
        try:
            _download_day(client, d)
            _update_tracker(d)
            print(f"Downloaded {d}")
        except Exception as exc:
            print(f"Failed {d}: {exc}", file=sys.stderr)
            failed.append(d)

    if failed:
        print(f"\n{len(failed)} day(s) failed:", file=sys.stderr)
        for d in failed:
            print(f"  {d}", file=sys.stderr)
        sys.exit(1)
