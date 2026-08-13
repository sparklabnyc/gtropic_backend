"""Write GeoJSON input as GeoParquet using geopandas."""

from __future__ import annotations

import argparse
import json
from pathlib import Path

import geopandas as gpd
import pyarrow.parquet as pq


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Convert an sf-written GeoJSON file to OGC GeoParquet."
    )
    parser.add_argument("--input", required=True, type=Path, help="Input GeoJSON path.")
    parser.add_argument(
        "--output", required=True, type=Path, help="Output Parquet path."
    )
    return parser.parse_args()


def main() -> None:
    args = parse_args()
    gdf = gpd.read_file(args.input)
    if gdf.crs is None:
        gdf = gdf.set_crs("EPSG:4326")
    else:
        gdf = gdf.to_crs("EPSG:4326")

    args.output.parent.mkdir(parents=True, exist_ok=True)
    gdf.to_parquet(args.output, compression="gzip", index=False)

    metadata = pq.ParquetFile(args.output).schema_arrow.metadata or {}
    geo_metadata = metadata.get(b"geo")
    if geo_metadata is None:
        raise RuntimeError(f"GeoParquet metadata missing from {args.output}")

    geo = json.loads(geo_metadata)
    version = geo.get("version")
    if version != "1.0.0":
        raise RuntimeError(f"Expected GeoParquet 1.0.0 metadata, found {version!r}")


if __name__ == "__main__":
    main()
