"""
j_check_mask_integrity.py
Cross-checks the static ERA5-Land mask against every hourly precip parquet.

The static mask (data/intermediate/04_precip/era5land_mask/masked_adm2.csv,
from i_derive_era5land_mask.R) lists the ADM2s that ERA5-Land never covers.
Independently, the hourly parquets in g_hourly_precip_data_per_year/ (which
are ERA5-Land only) show which ADM2s came out NA on every hour of the year.
The two sets must be identical for every year; if they are not, the mask or
the extraction changed and the ERA5 backfill would go to the wrong ADM2s.

ADM2s that are NA on some hours but not all are reported (not failed): they
point to missing hours/files, not to the mask.

Only years whose hourly parquet (or the mask) changed since the last passing
run are checked. Writes era5land_mask/integrity_report.txt and exits 1 on any
mismatch.
"""

import logging
import re
import sys
from pathlib import Path

import pandas as pd
import pyarrow.parquet as pq

from helpers.utils import ROOT_DIR, init_logging  # noqa: E402

# Paths ------------------------------------------------------------------------
PRECIP_INT_DIR = ROOT_DIR / "data" / "intermediate" / "04_precip"
HOURLY_PRECIP_DIR = PRECIP_INT_DIR / "g_hourly_precip_data_per_year"
MASK_DIR = PRECIP_INT_DIR / "era5land_mask"
MASKED_CSV = MASK_DIR / "masked_adm2.csv"
REPORT_PATH = MASK_DIR / "integrity_report.txt"
PASS_STAMP = MASK_DIR / "integrity_passed"  # touched only when every checked year passes

HOUR_COLUMNS = [f"hour_{hour}_mm" for hour in range(24)]

init_logging("4j")


# Helpers ----------------------------------------------------------------------
def na_sets(path: Path) -> tuple[set[str], set[str]]:
    """Return (all-NA ADM2s, partially-NA ADM2s) for one hourly parquet.

    Streams the file in batches so a full year never has to sit in memory.
    """
    aggs = []
    for batch in pq.ParquetFile(path).iter_batches(
        columns=["shapeID", *HOUR_COLUMNS], batch_size=1_000_000
    ):
        # Nulls come back as NaN, so notna() catches both.
        n_valid = sum(
            pd.notna(batch[c].to_numpy(zero_copy_only=False)).astype("int64")
            for c in HOUR_COLUMNS
        )
        df = pd.DataFrame({"shapeID": batch["shapeID"].to_pandas(), "n_valid": n_valid})
        aggs.append(df.groupby("shapeID")["n_valid"].agg(["sum", "size"]))

    t = pd.concat(aggs).groupby(level=0).sum()
    all_na = set(t.index[t["sum"] == 0])
    partial = set(t.index[(t["sum"] > 0) & (t["sum"] < t["size"] * 24)])
    return all_na, partial


def changed_since_pass(path: Path) -> bool:
    if not PASS_STAMP.exists():
        return True
    passed = PASS_STAMP.stat().st_mtime
    return max(path.stat().st_mtime, MASKED_CSV.stat().st_mtime) > passed


def fmt(ids: set[str]) -> str:
    return ", ".join(sorted(ids))


# Entry point ------------------------------------------------------------------
def main() -> None:
    if not MASKED_CSV.exists():
        logging.error(f"{MASKED_CSV} not found; run i_derive_era5land_mask.R first")
        sys.exit(1)
    mask = set(pd.read_csv(MASKED_CSV, dtype={"ADM2_ID": str})["ADM2_ID"])
    logging.info(f"Static mask: {len(mask)} ADM2(s)")

    paths = sorted(
        p for p in HOURLY_PRECIP_DIR.glob("*.parquet") if re.fullmatch(r"\d{4}", p.stem)
    )
    if not paths:
        logging.warning(f"No hourly parquets to check in {HOURLY_PRECIP_DIR}")
        return
    paths = [p for p in paths if changed_since_pass(p)]
    if not paths:
        logging.info("No hourly parquet or mask change since the last passing check")
        return

    lines = [f"Static mask: {len(mask)} ADM2s ({MASKED_CSV.name})", ""]
    failed_years = []

    for path in paths:
        year = int(path.stem)
        all_na, partial = na_sets(path)
        added, removed = all_na - mask, mask - all_na

        if added or removed:
            failed_years.append(year)
            status = "FAIL"
            logging.error(
                f"  * {year}: all-NA set ({len(all_na)}) != mask ({len(mask)}); "
                f"{len(added)} not in mask, {len(removed)} in mask but have data"
            )
        else:
            status = "ok"
            logging.info(f"  * {year}: all-NA set matches the mask ({len(all_na)})")

        lines.append(f"{year}: {status}  all_na={len(all_na)}  partial_na={len(partial)}")
        if added:
            lines.append(f"  all-NA but not in mask: {fmt(added)}")
        if removed:
            lines.append(f"  in mask but have data:  {fmt(removed)}")
        if partial:
            logging.warning(
                f"  * {year}: {len(partial)} ADM2(s) are NA on some hours only "
                "(missing hours/files, not the mask)"
            )
            lines.append(f"  partially NA: {fmt(partial)}")

    MASK_DIR.mkdir(parents=True, exist_ok=True)
    REPORT_PATH.write_text("\n".join(lines) + "\n")
    logging.info(f"Wrote {REPORT_PATH}")

    if failed_years:
        logging.error(
            f"Mask integrity check failed for {len(failed_years)} year(s): "
            f"{', '.join(map(str, failed_years))}"
        )
        sys.exit(1)
    PASS_STAMP.touch()
    logging.info(f"Mask integrity check passed for {len(paths)} year(s)")


if __name__ == "__main__":
    main()
