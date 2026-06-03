#!/usr/bin/env python3
"""
06_gen_flood_data.py
Generates flood exposure metrics per ADM2 per flood event for each year 2000-2026

Metrics:
  1. prop_flooded_pop  = population in (flood ∩ ADM2) / total ADM2 population
  2. prop_flooded_area = area of (flood ∩ ADM2) / total ADM2 area
  3. pop_cent_flooded  = 1 if ADM2 population centroid falls within flood polygon, else 0

Population sums use exactextract for area-weighted (fractional-pixel) extraction.
Only rows where prop_flooded_area > 0 are kept.

Output: 03_output/flood_data_{year}.parquet, columns:
  adm2_id, adm2_name, adm0_name, uuid, start_date, end_date,
  prop_flooded_area, prop_flooded_pop, pop_cent_flooded

Years are auto-discovered from 01_data/1c_pop_grids/pop_*.tif unless --years
is passed. Already-existing outputs are skipped. Run with --help for CLI options.
"""
import argparse
import logging
import os
import re
import sys
from concurrent.futures import ProcessPoolExecutor, as_completed
from pathlib import Path

import numpy as np
import pandas as pd
import geopandas as gpd
import shapely
from shapely.ops import unary_union
from shapely.strtree import STRtree
from exactextract import exact_extract

# ── Paths ─────────────────────────────────────────────────────────────────────
ROOT = Path(__file__).resolve().parents[1]

RAW_DIR   = ROOT / "data" / "raw"
INT_DIR   = ROOT / "data" / "intermediate"
FINAL_DIR = ROOT / "data" / "final"

FLOOD_PARQUET    = RAW_DIR / "groundsource_2026.parquet"
ADM2_GEOJSON     = RAW_DIR / "geoBoundariesCGAZ_ADM2.geojson"
ADM2_CACHE       = INT_DIR / "adm2_boundaries.cached.parquet"
POP_GRID_DIR     = INT_DIR / "01_interpolated_pop_data"
POP_CENTROID_DIR = INT_DIR / "03_pop_centroids"
OUTPUT_DIR       = FINAL_DIR / "06_flood_exposure_data"

EQUAL_AREA_CRS = "ESRI:54009"   # Mollweide — global equal-area

# ── Logging ───────────────────────────────────────────────────────────────────
def init_logging(name: str) -> logging.Logger:
    h = logging.StreamHandler()
    h.setFormatter(logging.Formatter(
        f"%(asctime)s [{name}] %(message)s",
        datefmt="%Y-%m-%d %H:%M:%S",
    ))
    log = logging.getLogger(name)
    log.setLevel(logging.INFO)
    log.handlers[:] = [h]
    log.propagate = False
    return log


log = init_logging("gen_flood_data")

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
        out[i] = float(s) if s == s else 0.0   # NaN → 0
    return out


OUTPUT_COLUMNS = [
    "adm2_id", "adm2_name", "adm0_name", "uuid",
    "start_date", "end_date",
    "prop_flooded_area", "prop_flooded_pop", "pop_cent_flooded",
]


# ── Per-year worker ───────────────────────────────────────────────────────────
def gen_flood_data(year: int) -> Path:
    log = init_logging(f"gen_flood_data:{year}")
    log.info(f"Generating flood data for {year}...")

    pop_raster_path  = str(POP_GRID_DIR / f"{year}.tif")
    pop_centroid_csv = POP_CENTROID_DIR / f"{year}.csv"
    output_path      = OUTPUT_DIR / f"flood_data_{year}.parquet"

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
    log.info(f"  * Flood events in {year}: {len(flood_year)}")

    if len(flood_year) == 0:
        log.info(f"  * No flood events; writing empty {output_path.name}")
        pd.DataFrame(columns=OUTPUT_COLUMNS).to_parquet(output_path, compression="gzip")
        return output_path

    # 2. ADM2 boundaries (cached as parquet on first call)
    adm2_gdf = load_adm2()
    log.info(f"  * ADM2 units: {len(adm2_gdf)}")

    # 3. Population centroids
    pop_df = pd.read_csv(pop_centroid_csv)
    pop_cents = gpd.GeoDataFrame(
        pop_df,
        geometry=gpd.points_from_xy(pop_df["weighted_x"], pop_df["weighted_y"]),
        crs="EPSG:4326",
    )

    # Flood STRtree (WGS84) — reused for ADM2 candidate filter and centroid containment
    flood_tree = STRtree(flood_year.geometry)

    # 4. ADM2s that intersect any flood (STRtree bulk query — no unary_union needed)
    adm2_hits = flood_tree.query(adm2_gdf.geometry.values, predicate="intersects")
    candidate_idx = np.unique(adm2_hits[0])
    candidate_adm2 = adm2_gdf.iloc[candidate_idx].reset_index(drop=True).copy()
    log.info(f"  * Candidate ADM2s intersecting floods: {len(candidate_adm2)}")

    # 5. Equal-area reprojection for area calculations
    flood_eq = flood_year.to_crs(EQUAL_AREA_CRS)
    adm2_eq  = candidate_adm2.to_crs(EQUAL_AREA_CRS)
    flood_eq["geometry"] = shapely.make_valid(flood_eq["geometry"].to_numpy())
    adm2_eq["geometry"]  = shapely.make_valid(adm2_eq["geometry"].to_numpy())
    adm2_eq["area_total_m2"] = adm2_eq.geometry.area

    adm2_area_tree = STRtree(adm2_eq.geometry)

    # 6. Centroid-in-flood map: ADM2 shapeID → set of flood uuids that contain it.
    # Single bulk STRtree query over all centroids; no pre-filter needed.
    cent_hits = flood_tree.query(pop_cents.geometry.values, predicate="within")
    shape_ids   = pop_cents["shapeID"].to_numpy()
    flood_uuids = flood_year["uuid"].to_numpy()
    cent_to_flood_uuids: dict[str, set] = {}
    for ci, fi in zip(cent_hits[0], cent_hits[1]):
        cent_to_flood_uuids.setdefault(shape_ids[ci], set()).add(flood_uuids[fi])

    # 7. Total ADM2 population (exactextract, area-weighted)
    log.info("  * Computing total ADM2 population (exactextract)...")
    totals_df = exact_extract(
        rast=pop_raster_path,
        vec=candidate_adm2,
        ops=["sum"],
        include_cols=["shapeID"],
        output="pandas",
    )
    adm2_total_pop = dict(zip(totals_df["shapeID"], totals_df["sum"]))

    # 8. Main loop: per-flood, batch pop over intersecting ADM2s
    log.info("  * Computing metrics per ADM2 × flood event...")
    records = []
    for i, flood_eq_row in flood_eq.iterrows():
        flood_wgs_row = flood_year.iloc[i]
        hit_idxs = adm2_area_tree.query(flood_eq_row.geometry, predicate="intersects")

        staged = []
        for idx in hit_idxs:
            adm2_eq_row  = adm2_eq.iloc[idx]
            adm2_wgs_row = candidate_adm2.iloc[idx]
            shape_id     = adm2_eq_row["shapeID"]

            inter_eq = adm2_eq_row.geometry.intersection(flood_eq_row.geometry)
            if inter_eq.is_empty:
                continue
            area_total = adm2_eq_row["area_total_m2"]
            prop_area  = float(inter_eq.area / area_total) if area_total > 0 else np.nan
            if not (prop_area > 0):
                continue

            inter_wgs = polygonal_part(
                adm2_wgs_row.geometry.intersection(flood_wgs_row.geometry)
            )
            staged.append({
                "shape_id":  shape_id,
                "adm2_eq":   adm2_eq_row,
                "prop_area": prop_area,
                "inter_wgs": inter_wgs,
            })

        if not staged:
            continue

        pop_flooded_list = pop_sum_batch(
            [s["inter_wgs"] for s in staged], pop_raster_path
        )

        uuid       = flood_wgs_row["uuid"]
        start_date = flood_wgs_row["start_date"]
        end_date   = flood_wgs_row["end_date"]

        for s, pop_flooded in zip(staged, pop_flooded_list):
            shape_id  = s["shape_id"]
            pop_total = adm2_total_pop.get(shape_id, 0.0)
            if pop_total != pop_total:           # NaN guard
                pop_total = 0.0
            prop_pop  = float(pop_flooded / pop_total) if pop_total > 0 else np.nan
            cent_flag = int(
                shape_id in cent_to_flood_uuids
                and uuid in cent_to_flood_uuids[shape_id]
            )

            records.append({
                "adm2_id":           shape_id,
                "adm2_name":         s["adm2_eq"].get("shapeName"),
                "adm0_name":         s["adm2_eq"].get("shapeGroup"),
                "uuid":              uuid,
                "start_date":        start_date,
                "end_date":          end_date,
                "prop_flooded_area": s["prop_area"],
                "prop_flooded_pop":  prop_pop,
                "pop_cent_flooded":  cent_flag,
            })

    result = pd.DataFrame(records, columns=OUTPUT_COLUMNS)
    log.info(f"  * Writing {output_path.name} ({len(result)} rows)...")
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
            "Defaults to all years discovered from 01_data/1c_pop_grids/pop_*.tif."
        ),
    )
    parser.add_argument(
        "--num-workers",
        type=int,
        default=max_workers,
        metavar="N",
        help=(
            "Number of parallel year-level workers. 1 runs sequentially. "
            "Capped at floor(cpu_count() / 2) (default) to prevent memory exhaustion."
        ),
    )
    args = parser.parse_args()

    if args.num_workers > max_workers:
        log.warning(
            f"num-workers={args.num_workers} exceeds {max_workers} "
            f"(half of the {cores} cores available). "
            f"Lowering to {max_workers} to prevent speed degradation and memory issues."
        )
        args.num_workers = max_workers
    args.num_workers = max(1, args.num_workers)

    OUTPUT_DIR.mkdir(parents=True, exist_ok=True)

    all_years = args.years if args.years is not None else discover_years()
    if not all_years:
        log.error("No years to process (no --years passed and no pop_*.tif found).")
        sys.exit(1)

    done_set = {
        y for y in all_years
        if (OUTPUT_DIR / f"flood_data_{y}.parquet").exists()
    }
    pending = [y for y in all_years if y not in done_set]

    log.info(f"{len(done_set)}/{len(all_years)} output files already exist")
    log.info(f"{len(pending)} years to generate")

    if not pending:
        return

    # Pre-build ADM2 cache once, sequentially, before workers spin up.
    # Avoids race conditions where multiple workers try to write the cache file.
    if not ADM2_CACHE.exists() or ADM2_CACHE.stat().st_mtime < ADM2_GEOJSON.stat().st_mtime:
        log.info("Building ADM2 cache (one-time)...")
        load_adm2()

    if args.num_workers > 1:
        log.info(f"Using {args.num_workers} workers (process pool)")
        with ProcessPoolExecutor(max_workers=args.num_workers) as ex:
            futures = {ex.submit(gen_flood_data, y): y for y in pending}
            for fut in as_completed(futures):
                y = futures[fut]
                try:
                    fut.result()
                except Exception:
                    log.exception(f"Year {y} failed")
                    raise
    else:
        log.info("Using 1 worker (sequential)")
        for y in pending:
            gen_flood_data(y)


if __name__ == "__main__":
    main()
