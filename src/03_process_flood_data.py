"""
03_process_flood_data.py
Generates flood exposure metrics per ADM2 per flood event for each year 2000-2026

Metrics:
  1. prop_flooded_pop  = population in (flood ∩ ADM2) / total ADM2 population
  2. prop_flooded_area = area of (flood ∩ ADM2) / total ADM2 area
  3. pop_cent_flooded  = 1 if ADM2 population centroid falls within flood polygon, else 0

Flooded-population numerators use exactextract for area-weighted
(fractional-pixel) extraction. Total ADM2 population denominators are read from
data/final/01_pop/{year}.parquet.

Output: data/final/03_flood/{year}.parquet, columns:
  ADM2_ID, FLOOD_ID, FLOOD_START_DATE, FLOOD_END_DATE,
  PROP_FLOODED_AREA, PROP_FLOODED_POP, FLOODED_POP_CENTROID

Years are auto-discovered from
data/intermediate/01_pop_data/a_interpolated_pop_rasters/*.tif unless --years
is passed. Already-existing outputs are skipped. Run with --help for CLI options.
"""

import argparse
import logging
import multiprocessing
import os
import re
import sys
from concurrent.futures import ProcessPoolExecutor, as_completed
from logging.handlers import QueueHandler, QueueListener
from pathlib import Path

import numpy as np
import pandas as pd
import geopandas as gpd
import shapely
from shapely.ops import unary_union
from shapely.strtree import STRtree
from exactextract import exact_extract

# Import utils for logging and root directory
from utils import init_logging, ROOT_DIR

# ── Paths ─────────────────────────────────────────────────────────────────────
RAW_DIR = ROOT_DIR / "data" / "raw"
INT_DIR = ROOT_DIR / "data" / "intermediate"
FINAL_DIR = ROOT_DIR / "data" / "final"

FLOOD_PARQUET = RAW_DIR / "groundsource_2026.parquet"
ADM2_GEOJSON = RAW_DIR / "geoBoundariesCGAZ_ADM2.geojson"
ADM2_CACHE = INT_DIR / "adm2_boundaries.cached.parquet"
POP_GRID_DIR = INT_DIR / "01_pop_data" / "a_interpolated_pop_rasters"
POP_DIR = FINAL_DIR / "01_pop"
FLOOD_OUTPUT_DIR = FINAL_DIR / "03_flood"

EQUAL_AREA_CRS = "ESRI:54009"  # Mollweide — global equal-area

# ── Logging ───────────────────────────────────────────────────────────────────
init_logging("03")


# ── Helpers ───────────────────────────────────────────────────────────────────
def parse_year_range(s: str) -> list[int]:
    m = re.fullmatch(r"\s*(\d{4})\s*-\s*(\d{4})\s*", s)
    if not m:
        raise argparse.ArgumentTypeError(f"Expected YYYY-YYYY, got: {s!r}")
    a, b = int(m.group(1)), int(m.group(2))
    if a > b:
        raise argparse.ArgumentTypeError(f"Empty range: {s!r}")
    return list(range(a, b + 1))


def discover_years() -> list[int]:
    years = []
    for p in sorted(POP_GRID_DIR.glob("*.tif")):
        m = re.fullmatch(r"(\d{4})", p.stem)
        if m:
            years.append(int(m.group(1)))
    return years


def polygonal_part(geom):
    """Return Polygon/MultiPolygon parts of geom, or None.

    Intersections in lon/lat can come back as GeometryCollections containing
    boundary lines/points; exact_extract expects polygonal input.
    """
    if geom is None or geom.is_empty:
        return None
    if geom.geom_type in ("Polygon", "MultiPolygon"):
        return geom
    if geom.geom_type == "GeometryCollection":
        polys = [g for g in geom.geoms if g.geom_type in ("Polygon", "MultiPolygon")]
        if not polys:
            return None
        return unary_union(polys)
    return None


def load_adm2() -> gpd.GeoDataFrame:
    """Load ADM2 boundaries in WGS84 with valid geometries, cached as parquet.

    Reads the geoBoundaries CGAZ geojson on first call, reprojects to WGS84 and
    repairs geometries, then caches the result as parquet; subsequent calls
    (this process and future runs) read the cache, which is much faster than
    re-reading + reprojecting + validating the geojson.
    """
    if (
        ADM2_CACHE.exists()
        and ADM2_CACHE.stat().st_mtime >= ADM2_GEOJSON.stat().st_mtime
    ):
        return gpd.read_parquet(ADM2_CACHE)
    g = gpd.read_file(ADM2_GEOJSON).to_crs("EPSG:4326")
    g["geometry"] = shapely.make_valid(g["geometry"].to_numpy())
    g.to_parquet(ADM2_CACHE)
    return g


def pop_sum_batch(geoms, raster_path: str, crs: str = "EPSG:4326") -> list[float]:
    """Population sum for each geometry via exactextract; None/empty → 0.0."""
    out = [0.0] * len(geoms)
    keep = [(i, g) for i, g in enumerate(geoms) if g is not None and not g.is_empty]
    if not keep:
        return out
    idxs, valid_geoms = zip(*keep)
    gdf = gpd.GeoDataFrame(geometry=list(valid_geoms), crs=crs)
    df = exact_extract(rast=raster_path, vec=gdf, ops=["sum"], output="pandas")
    sums = df["sum"].tolist()
    for i, s in zip(idxs, sums):
        out[i] = float(s) if s == s else 0.0  # NaN → 0
    return out


OUTPUT_COLUMNS = [
    "ADM2_ID",
    "FLOOD_ID",
    "FLOOD_START_DATE",
    "FLOOD_END_DATE",
    "PROP_FLOODED_AREA",
    "PROP_FLOODED_POP",
    "FLOODED_POP_CENTROID",
]


# ── Multiprocessing log serialisation ─────────────────────────────────────────
def _worker_init(queue: multiprocessing.Queue) -> None:
    """Runs once per worker process before any tasks are dispatched.

    Strips every handler that init_logging (called at module import time) added
    to the root logger and replaces them with a single QueueHandler.  All log
    records emitted by the worker are therefore shipped to the shared queue,
    where the main-process QueueListener dequeues and emits them one at a time
    through the real handlers — eliminating interleaved output entirely.

    Note: on 'spawn' platforms (macOS, Windows) this module is re-imported in
    each worker, so init_logging("03") fires again and installs a fresh
    StreamHandler before we arrive here.  On 'fork' platforms (Linux) the
    handler is inherited.  Either way, clearing root.handlers and installing the
    QueueHandler is correct and sufficient.
    """
    root = logging.getLogger()
    root.handlers = []
    root.addHandler(QueueHandler(queue))
    root.setLevel(logging.DEBUG)


class _YearFilter(logging.Filter):
    """Prepends '[YYYY]' to every log record's message.

    Installed on the root logger at the start of gen_flood_data and removed in
    a finally block when the function exits.  Because ProcessPoolExecutor
    workers execute tasks one at a time, there is no concurrent access within a
    process and the filter is always scoped to exactly one year.

    The mutation happens before QueueHandler serialises the record, so the year
    tag survives the queue round-trip and appears correctly in the listener's
    formatted output — no changes to utils.py or the format string required.
    """

    def __init__(self, year: int) -> None:
        super().__init__()
        self._prefix = f"[{year}]"

    def filter(self, record: logging.LogRecord) -> bool:
        # Consume any %-style args first so the prefix is prepended to the
        # fully-rendered message, not to a raw format string.
        record.msg = f"{self._prefix} {record.getMessage()}"
        record.args = None
        return True


# ── Per-year worker ───────────────────────────────────────────────────────────
def gen_flood_data(year: int) -> Path:
    year_filter = _YearFilter(year)
    logging.getLogger().addFilter(year_filter)
    try:
        return _gen_flood_data_inner(year)
    finally:
        logging.getLogger().removeFilter(year_filter)


def _gen_flood_data_inner(year: int) -> Path:
    logging.info(f"Generating flood data for {year}...")

    pop_raster_path = str(POP_GRID_DIR / f"{year}.tif")
    pop_path = POP_DIR / f"{year}.parquet"
    output_path = FLOOD_OUTPUT_DIR / f"{year}.parquet"

    # 1. Flood events for this year (pyarrow predicate pushdown — prunes row groups).
    # A flood is assigned to the year of its start_date and kept whole, even if
    # end_date spills into the next year — so each event appears in exactly one
    # yearly file.
    flood_year = (
        gpd.read_parquet(
            FLOOD_PARQUET,
            filters=[
                ("start_date", ">=", f"{year}-01-01"),
                ("start_date", "<=", f"{year}-12-31"),
            ],
        )
        .set_crs("EPSG:4326", allow_override=True)
        .reset_index(drop=True)
        .copy()
    )
    flood_year["geometry"] = shapely.make_valid(flood_year["geometry"].to_numpy())
    logging.info(f"  * Flood events in {year}: {len(flood_year)}")

    if len(flood_year) == 0:
        logging.info(f"  * No flood events; writing empty {output_path.name}")
        pd.DataFrame(columns=OUTPUT_COLUMNS).to_parquet(output_path, compression="gzip")
        return output_path

    # 2. ADM2 boundaries (cached as parquet on first call)
    adm2_gdf = load_adm2()
    logging.info(f"  * ADM2 units: {len(adm2_gdf)}")

    # 3. Population totals and centroids
    pop_df = pd.read_parquet(pop_path)
    missing_cols = {
        "ADM2_ID",
        "POP",
        "POP_CENTROID_LON",
        "POP_CENTROID_LAT",
    } - set(pop_df.columns)
    if missing_cols:
        raise ValueError(f"{pop_path} missing required columns: {sorted(missing_cols)}")

    duplicate_mask = pop_df["ADM2_ID"].duplicated(keep="first")
    if duplicate_mask.any():
        logging.warning(
            f"  * {pop_path.name}: dropping {duplicate_mask.sum()} duplicate "
            "ADM2_ID population row(s)"
        )
        pop_df = pop_df.loc[~duplicate_mask].copy()

    adm2_total_pop = dict(zip(pop_df["ADM2_ID"], pop_df["POP"]))
    pop_cents = gpd.GeoDataFrame(
        pop_df,
        geometry=gpd.points_from_xy(
            pop_df["POP_CENTROID_LON"], pop_df["POP_CENTROID_LAT"]
        ),
        crs="EPSG:4326",
    )

    # Flood STRtree (WGS84) — reused for ADM2 candidate filter and centroid containment
    flood_tree = STRtree(flood_year.geometry)

    # 4. ADM2s that intersect any flood (STRtree bulk query — no unary_union needed)
    adm2_hits = flood_tree.query(adm2_gdf.geometry.values, predicate="intersects")
    candidate_idx = np.unique(adm2_hits[0])
    candidate_adm2 = adm2_gdf.iloc[candidate_idx].reset_index(drop=True).copy()
    logging.info(f"  * Candidate ADM2s intersecting floods: {len(candidate_adm2)}")

    # 5. Equal-area reprojection for area calculations
    flood_eq = flood_year.to_crs(EQUAL_AREA_CRS)
    adm2_eq = candidate_adm2.to_crs(EQUAL_AREA_CRS)
    flood_eq["geometry"] = shapely.make_valid(flood_eq["geometry"].to_numpy())
    adm2_eq["geometry"] = shapely.make_valid(adm2_eq["geometry"].to_numpy())
    adm2_eq["area_total_m2"] = adm2_eq.geometry.area

    adm2_area_tree = STRtree(adm2_eq.geometry)

    # 6. Centroid-in-flood map: ADM2_ID -> set of flood uuids that contain it.
    # Single bulk STRtree query over all centroids; no pre-filter needed.
    cent_hits = flood_tree.query(pop_cents.geometry.values, predicate="within")
    shape_ids = pop_cents["ADM2_ID"].to_numpy()
    flood_uuids = flood_year["uuid"].to_numpy()
    cent_to_flood_uuids: dict[str, set] = {}
    for ci, fi in zip(cent_hits[0], cent_hits[1]):
        cent_to_flood_uuids.setdefault(shape_ids[ci], set()).add(flood_uuids[fi])

    # 7. Main loop: per-flood, batch pop over intersecting ADM2s
    logging.info("  * Computing metrics per ADM2 x flood event...")
    records = []
    for i, flood_eq_row in flood_eq.iterrows():
        flood_wgs_row = flood_year.iloc[i]
        hit_idxs = adm2_area_tree.query(flood_eq_row.geometry, predicate="intersects")

        staged = []
        for idx in hit_idxs:
            adm2_eq_row = adm2_eq.iloc[idx]
            adm2_wgs_row = candidate_adm2.iloc[idx]
            shape_id = adm2_eq_row["shapeID"]

            inter_eq = adm2_eq_row.geometry.intersection(flood_eq_row.geometry)
            if inter_eq.is_empty:
                continue
            area_total = adm2_eq_row["area_total_m2"]
            prop_area = float(inter_eq.area / area_total) if area_total > 0 else np.nan

            inter_wgs = polygonal_part(
                adm2_wgs_row.geometry.intersection(flood_wgs_row.geometry)
            )
            staged.append(
                {
                    "shape_id": shape_id,
                    "adm2_eq": adm2_eq_row,
                    "prop_area": prop_area,
                    "inter_wgs": inter_wgs,
                }
            )

        if not staged:
            continue

        pop_flooded_list = pop_sum_batch(
            [s["inter_wgs"] for s in staged], pop_raster_path
        )

        uuid = flood_wgs_row["uuid"]
        start_date = flood_wgs_row["start_date"]
        end_date = flood_wgs_row["end_date"]

        for s, pop_flooded in zip(staged, pop_flooded_list):
            shape_id = s["shape_id"]
            pop_total = adm2_total_pop.get(shape_id, 0.0)
            if pop_total != pop_total:  # NaN guard
                pop_total = 0.0
            prop_pop = float(pop_flooded / pop_total) if pop_total > 0 else np.nan
            cent_flag = bool(
                shape_id in cent_to_flood_uuids
                and uuid in cent_to_flood_uuids[shape_id]
            )

            records.append(
                {
                    "ADM2_ID": shape_id,
                    "FLOOD_ID": uuid,
                    "FLOOD_START_DATE": start_date,
                    "FLOOD_END_DATE": end_date,
                    "PROP_FLOODED_AREA": s["prop_area"],
                    "PROP_FLOODED_POP": prop_pop,
                    "FLOODED_POP_CENTROID": cent_flag,
                }
            )

    result = pd.DataFrame(records, columns=OUTPUT_COLUMNS)

    logging.info(f"  * Writing {output_path.name} ({len(result)} rows)...")
    result.to_parquet(output_path, compression="gzip")
    return output_path


# ── Entry point ───────────────────────────────────────────────────────────────
def main() -> None:
    cores = os.cpu_count() or 2
    max_workers = max(1, cores // 2)

    parser = argparse.ArgumentParser(
        description="Generate flood exposure metrics per ADM2 per flood event."
    )
    parser.add_argument(
        "--years",
        type=parse_year_range,
        default=None,
        metavar="YYYY-YYYY",
        help=(
            "Year range to process (e.g. 2000-2026). "
            "Defaults to all years discovered from "
            "data/intermediate/01_pop_data/a_interpolated_pop_rasters/*.tif."
        ),
    )
    parser.add_argument(
        "--num-workers",
        type=int,
        default=1,
        metavar="N",
        help=(
            "Number of parallel year-level workers. 1 runs sequentially (default). "
            "Capped at floor(cpu_count() / 2) (default) to prevent memory exhaustion."
        ),
    )
    args = parser.parse_args()

    if args.num_workers > max_workers:
        logging.warning(
            f"num-workers={args.num_workers} exceeds {max_workers} "
            f"(half of the {cores} cores available). "
            f"Lowering to {max_workers} to prevent speed degradation and memory issues."
        )
        args.num_workers = max_workers
    args.num_workers = max(1, args.num_workers)

    FLOOD_OUTPUT_DIR.mkdir(parents=True, exist_ok=True)

    all_years = args.years if args.years is not None else discover_years()
    if not all_years:
        logging.error("No years to process (no --years passed and no pop_*.tif found).")
        sys.exit(1)

    pop_years = {
        int(p.stem) for p in POP_DIR.glob("*.parquet") if re.fullmatch(r"\d{4}", p.stem)
    }
    missing_pop = sorted(set(all_years) - pop_years)
    for year in missing_pop:
        logging.warning(f"Skipping {year}; missing data/final/01_pop/{year}.parquet")
    all_years = [year for year in all_years if year in pop_years]
    if not all_years:
        logging.error("No years to process after checking required population inputs.")
        sys.exit(1)

    done_set = {y for y in all_years if (FLOOD_OUTPUT_DIR / f"{y}.parquet").exists()}
    pending = [y for y in all_years if y not in done_set]

    logging.info(f"{len(done_set)}/{len(all_years)} output files already exist")
    logging.info(f"{len(pending)} years to generate")

    if not pending:
        return

    # Pre-build ADM2 cache once, sequentially, before workers spin up.
    # Avoids race conditions where multiple workers try to write the cache file.
    if (
        not ADM2_CACHE.exists()
        or ADM2_CACHE.stat().st_mtime < ADM2_GEOJSON.stat().st_mtime
    ):
        logging.info("Building ADM2 cache (one-time)...")
        load_adm2()

    if args.num_workers > 1:
        logging.info(f"Using {args.num_workers} workers (process pool)")

        # One shared queue for all worker processes.  multiprocessing.Queue is
        # picklable and safe to pass via ProcessPoolExecutor initargs on both
        # fork (Linux) and spawn (macOS / Windows) start methods.
        log_queue: multiprocessing.Queue = multiprocessing.Queue()

        # Snapshot the handlers that init_logging installed on the root logger.
        # The QueueListener will own these and call their emit() one record at a
        # time from a dedicated thread — no two records can interleave.
        root_handlers = logging.getLogger().handlers[:]
        listener = QueueListener(log_queue, *root_handlers, respect_handler_level=True)
        listener.start()

        try:
            with ProcessPoolExecutor(
                max_workers=args.num_workers,
                # _worker_init runs once in each worker process immediately after
                # it is spawned/forked, before any task function is called.  It
                # replaces the worker's StreamHandler with a QueueHandler so that
                # every logging.* call in gen_flood_data() enqueues a LogRecord
                # instead of writing directly to stderr.
                initializer=_worker_init,
                initargs=(log_queue,),
            ) as ex:
                futures = {ex.submit(gen_flood_data, y): y for y in pending}
                for fut in as_completed(futures):
                    y = futures[fut]
                    try:
                        fut.result()
                    except Exception:
                        logging.exception(f"Year {y} failed")
                        raise
        finally:
            # Stop the listener only after the executor has fully shut down
            # (ProcessPoolExecutor.__exit__ calls shutdown(wait=True) before
            # the finally block runs).  All workers have therefore exited and
            # flushed their queue puts; stop() drains any remaining records
            # before joining the listener thread.
            listener.stop()

    else:
        logging.info("Using 1 worker (sequential)")
        for y in pending:
            gen_flood_data(y)


if __name__ == "__main__":
    main()
