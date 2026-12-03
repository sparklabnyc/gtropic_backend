"""Write the finalized G-TROPIC data codebook from canonical metadata.

Year coverage is discovered from the finalized parquet files so the codebook
does not need an annual manual update. Column definitions live here rather than
in each dataset entry: a field with the same name consequently has identical
type, unit, description, and provenance everywhere it is published.
"""

from __future__ import annotations

import argparse
from copy import deepcopy
import json
import logging
import os
from pathlib import Path
import re
import tempfile

import pyarrow.parquet as pq

from helpers.utils import ROOT_DIR, init_logging


DEFAULT_DATA_DIR = ROOT_DIR / "data" / "final"
YEAR_FILE_RE = re.compile(r"^(\d{4})\.parquet$")
CODEBOOK_VERSION = "1.0.0"


def _column(
    column_type: str,
    unit: str | None,
    description: str,
    raw_provenance: list[str],
) -> dict:
    """Create one reusable column definition."""
    return {
        "type": column_type,
        "unit": unit,
        "description": description,
        "raw_provenance": raw_provenance,
    }


# Every final-table field has exactly one definition. Dataset specifications
# below reference these definitions by name, preventing metadata drift across
# files that share a column.
COLUMN_METADATA = {
    "ADM2_ID": _column(
        "string",
        None,
        "Unique ADM2 administrative unit identifier. This is the geoBoundaries "
        "shapeID and the join key across G-TROPIC tables.",
        ["geoboundaries_adm2.shapeID"],
    ),
    "ADM2_NAME": _column(
        "string",
        None,
        "ADM2 administrative unit name from geoBoundaries.",
        ["geoboundaries_adm2.shapeName"],
    ),
    "ADM2_GROUP": _column(
        "string",
        None,
        "Country or territory grouping code for the ADM2 unit, generally an "
        "ISO-like three-character code from geoBoundaries shapeGroup.",
        ["geoboundaries_adm2.shapeGroup"],
    ),
    "WHO_ENTITY": _column(
        "string",
        None,
        "Country or territory entity name joined from the WHO regions lookup, "
        "with explicit pipeline corrections for selected entities.",
        ["who_regions.Entity", "geoboundaries_adm2.shapeGroup"],
    ),
    "WHO_REGION": _column(
        "string",
        None,
        "World Health Organization region for the ADM2 unit's country or "
        "territory, with explicit pipeline corrections for selected entities.",
        [
            "who_regions.World regions according to WHO",
            "geoboundaries_adm2.shapeGroup",
        ],
    ),
    "POP": _column(
        "double",
        "persons",
        "Estimated total population within the ADM2 boundary for the file year. "
        "Values are area-weighted exact sums of GHSL population raster cells "
        "after yearly raster interpolation between GHSL anchor years where needed.",
        ["ghsl_population raster cell values", "geoboundaries_adm2 geometry"],
    ),
    "POP_CENTROID_LON": _column(
        "double",
        "decimal degrees east, WGS84",
        "Longitude of the ADM2 population-weighted centroid for the file year. "
        "For ADM2 units with zero or missing population, the geometry centroid "
        "is used as a fallback.",
        ["ghsl_population raster cell values", "geoboundaries_adm2 geometry"],
    ),
    "POP_CENTROID_LAT": _column(
        "double",
        "decimal degrees north, WGS84",
        "Latitude of the ADM2 population-weighted centroid for the file year. "
        "For ADM2 units with zero or missing population, the geometry centroid "
        "is used as a fallback.",
        ["ghsl_population raster cell values", "geoboundaries_adm2 geometry"],
    ),
    "TIMEZONE": _column(
        "string",
        "IANA timezone name",
        "IANA timezone assigned at the ADM2 population-weighted centroid, such "
        "as Asia/Kabul. Used to convert UTC storm and precipitation times to "
        "local dates and datetimes.",
        ["timezonefinder lookup", "POP_CENTROID_LON", "POP_CENTROID_LAT"],
    ),
    "STORM_ID": _column(
        "string",
        None,
        "IBTrACS storm identifier SID and the join key across wind tables.",
        ["ibtracs.SID"],
    ),
    "STORM_NAME": _column(
        "string",
        None,
        "Human-readable storm name generated from IBTrACS NAME and SEASON, for "
        "example Melissa-2025.",
        ["ibtracs.NAME", "ibtracs.SEASON"],
    ),
    "STORM_GENESIS_DATE_UTC": _column(
        "date",
        "UTC calendar date",
        "UTC calendar date of the storm's first IBTrACS observation, defined as "
        "as.Date(min(ISO_TIME)) grouped by SID. Yearly wind files are partitioned "
        "by this date's calendar year.",
        ["ibtracs.ISO_TIME", "ibtracs.SID"],
    ),
    "USA_ATCF_ID": _column(
        "string",
        None,
        "ATCF identifier reported in IBTrACS USA_ATCF_ID.",
        ["ibtracs.USA_ATCF_ID"],
    ),
    "LOCAL_DATETIME_STORM_CLOSEST": _column(
        "string",
        "ISO 8601 local datetime with UTC offset",
        "Local datetime when the interpolated storm track was closest to the "
        "ADM2 population-weighted centroid. Converted from UTC using the ADM2 "
        "TIMEZONE. Guaranteed non-null and formatted as fixed-width ISO 8601 "
        "YYYY-MM-DDTHH:MM:SS+/-HH:MM; the first 10 characters are the local "
        "calendar date.",
        [
            "ibtracs.ISO_TIME",
            "ibtracs.USA_LAT",
            "ibtracs.USA_LON",
            "population.TIMEZONE",
        ],
    ),
    "LOCAL_DATETIME_MAX_WIND": _column(
        "string",
        "ISO 8601 local datetime with UTC offset",
        "Local datetime of maximum modeled best-track wind at the ADM2 "
        "population-weighted centroid. May be missing when only wind-radii "
        "exposure is available.",
        [
            "ibtracs.ISO_TIME",
            "ibtracs.USA_LAT",
            "ibtracs.USA_LON",
            "ibtracs.USA_WIND",
            "stormwindmodel",
            "population.TIMEZONE",
        ],
    ),
    "STORM_DIST_KM": _column(
        "double",
        "kilometers",
        "Minimum great-circle distance between the ADM2 population-weighted "
        "centroid and the interpolated storm track.",
        [
            "ibtracs.USA_LAT",
            "ibtracs.USA_LON",
            "population.POP_CENTROID_LAT",
            "population.POP_CENTROID_LON",
        ],
    ),
    "VMAX_SUST_MS": _column(
        "double",
        "meters per second",
        "Maximum modeled sustained wind speed at the ADM2 population-weighted "
        "centroid from the stormwindmodel best-track calculation.",
        ["ibtracs.USA_LAT", "ibtracs.USA_LON", "ibtracs.USA_WIND", "stormwindmodel"],
    ),
    "SUST_DUR_MINUTES": _column(
        "double",
        "minutes",
        "Duration of modeled sustained wind exposure from the stormwindmodel "
        "best-track calculation.",
        ["ibtracs.USA_LAT", "ibtracs.USA_LON", "ibtracs.USA_WIND", "stormwindmodel"],
    ),
    "VMAX_GUST_MS": _column(
        "double",
        "meters per second",
        "Maximum modeled gust wind speed at the ADM2 population-weighted "
        "centroid from the stormwindmodel best-track calculation.",
        ["ibtracs.USA_LAT", "ibtracs.USA_LON", "ibtracs.USA_WIND", "stormwindmodel"],
    ),
    "GUST_DUR_MINUTES": _column(
        "double",
        "minutes",
        "Duration of modeled gust wind exposure from the stormwindmodel "
        "best-track calculation.",
        ["ibtracs.USA_LAT", "ibtracs.USA_LON", "ibtracs.USA_WIND", "stormwindmodel"],
    ),
    "WIND_RADII_VMAX_SUST_MS": _column(
        "double",
        "meters per second",
        "Peak sustained wind band from reported IBTrACS wind radii at the ADM2 "
        "population-weighted centroid. Values are derived from 34, 50, and 64 "
        "knot quadrant radii and converted from knots to meters per second. "
        "Missing values mean no wind-radii-derived exposure was available for "
        "the pair.",
        [
            "ibtracs.USA_R34_*",
            "ibtracs.USA_R50_*",
            "ibtracs.USA_R64_*",
            "ibtracs.USA_LAT",
            "ibtracs.USA_LON",
        ],
    ),
    "WIND_RADII_SUST_DUR_MINUTES": _column(
        "double",
        "minutes",
        "Duration spent inside the reported 34-knot wind-radius envelope, "
        "calculated on 15-minute interpolated storm steps. Missing values mean "
        "no wind-radii-derived exposure was available for the pair.",
        ["ibtracs.USA_R34_*", "ibtracs.USA_LAT", "ibtracs.USA_LON"],
    ),
    "FLOOD_ID": _column(
        "string",
        None,
        "Unique flood event identifier from the Groundsource flood data.",
        ["groundsource_flood.uuid"],
    ),
    "FLOOD_START_DATE": _column(
        "string",
        "calendar date, YYYY-MM-DD",
        "Flood event start date. The yearly file is keyed by this date's year.",
        ["groundsource_flood.start_date"],
    ),
    "FLOOD_END_DATE": _column(
        "string",
        "calendar date, YYYY-MM-DD",
        "Flood event end date.",
        ["groundsource_flood.end_date"],
    ),
    "PROP_FLOODED_AREA": _column(
        "double",
        "proportion, 0-1",
        "Proportion of ADM2 land area intersected by the flood polygon. Areas "
        "are calculated after reprojection to a global equal-area CRS.",
        ["groundsource_flood.geometry", "geoboundaries_adm2.geometry"],
    ),
    "PROP_FLOODED_POP": _column(
        "double",
        "proportion, 0-1",
        "Estimated proportion of the ADM2 population inside the flood polygon. "
        "Numerator is an area-weighted exact extraction of the yearly "
        "interpolated GHSL population raster over the flood-ADM2 intersection; "
        "denominator is population.POP for the ADM2 and year.",
        [
            "groundsource_flood.geometry",
            "geoboundaries_adm2.geometry",
            "ghsl_population raster cell values",
            "population.POP",
        ],
    ),
    "FLOODED_POP_CENTROID": _column(
        "boolean",
        None,
        "TRUE if the ADM2 population-weighted centroid falls within the flood "
        "polygon; FALSE otherwise.",
        [
            "groundsource_flood.geometry",
            "population.POP_CENTROID_LON",
            "population.POP_CENTROID_LAT",
        ],
    ),
    "LOCAL_DATE": _column(
        "date",
        "calendar date in ADM2 local timezone",
        "Local calendar date after converting hourly UTC ERA5-Land timestamps "
        "to the ADM2 TIMEZONE. In parquet this may read as an R Date or Python "
        "date depending on reader settings.",
        ["era5_land_precip valid_time", "population.TIMEZONE"],
    ),
    "PRECIP_MM": _column(
        "double",
        "millimeters per local day",
        "Daily precipitation total for the ADM2 local date. ERA5-Land "
        "total_precipitation is de-accumulated from hourly forecast-cycle "
        "accumulations, area-weighted to ADM2 polygons, converted from meters "
        "to millimeters, and summed over local-day hours. ADM2s that lie entirely "
        "inside the ERA5-Land land-sea mask (no valid ERA5-Land cell; listed in "
        "era5land_mask/masked_adm2.csv) instead use the hourly ERA5 "
        "total_precipitation of the ERA5 0.25 degree cell nearest to a point "
        "inside the ADM2.",
        [
            "era5_land_precip.total_precipitation",
            "era5_precip.total_precipitation",
            "geoboundaries_adm2.geometry",
            "population.TIMEZONE",
        ],
    ),
    "ISO_TIME": _column(
        "timestamp",
        "UTC",
        "Raw IBTrACS observation time in UTC.",
        ["ibtracs.ISO_TIME"],
    ),
    "LAT": _column(
        "double",
        "decimal degrees north, WGS84",
        "Storm center latitude from IBTrACS USA_LAT.",
        ["ibtracs.USA_LAT"],
    ),
    "LON": _column(
        "double",
        "decimal degrees east, WGS84",
        "Storm center longitude from IBTrACS USA_LON, normalized to the -180 "
        "to 180 convention.",
        ["ibtracs.USA_LON"],
    ),
    "USA_WIND": _column(
        "double",
        "knots",
        "USA agency wind speed as reported by IBTrACS.",
        ["ibtracs.USA_WIND"],
    ),
    "USA_PRES": _column(
        "double",
        "hPa",
        "USA agency central pressure as reported by IBTrACS.",
        ["ibtracs.USA_PRES"],
    ),
    "USA_STATUS": _column(
        "string",
        None,
        "USA agency storm classification as reported by IBTrACS.",
        ["ibtracs.USA_STATUS"],
    ),
    "USA_RMW": _column(
        "double",
        "nautical miles",
        "USA agency radius of maximum wind as reported by IBTrACS.",
        ["ibtracs.USA_RMW"],
    ),
    "BASIN": _column("string", None, "IBTrACS basin code.", ["ibtracs.BASIN"]),
    "SEASON": _column(
        "integer",
        None,
        "IBTrACS season label; not used for yearly file assignment.",
        ["ibtracs.SEASON"],
    ),
    "geometry": _column(
        "WKB geometry",
        "EPSG:4326",
        "ADM2 geometry following the OGC GeoParquet 1.0.0 convention.",
        ["geoboundaries_adm2.geometry"],
    ),
}


DATASET_SPECS = [
    {
        "id": "adm2_metadata",
        "path_pattern": "metadata/adm2.parquet",
        "file_type": "parquet",
        "grain": "one row per ADM2 administrative unit",
        "description": "ADM2 lookup table for administrative names, country or territory grouping, and WHO regional metadata.",
        "primary_key": ["ADM2_ID"],
        "columns": ["ADM2_ID", "ADM2_NAME", "ADM2_GROUP", "WHO_ENTITY", "WHO_REGION"],
    },
    {
        "id": "population",
        "path_pattern": "01_pop/YYYY.parquet",
        "file_type": "yearly parquet",
        "grain": "one row per ADM2 administrative unit per year",
        "description": "Annual ADM2 population totals, population-weighted centroids, and centroid timezone assignments.",
        "primary_key": ["ADM2_ID"],
        "columns": [
            "ADM2_ID",
            "POP",
            "POP_CENTROID_LON",
            "POP_CENTROID_LAT",
            "TIMEZONE",
        ],
    },
    {
        "id": "wind_exposures",
        "path_pattern": "02_wind/exposures/YYYY.parquet",
        "file_type": "yearly parquet",
        "grain": "one row per ADM2-storm pair with nonzero best-track or wind-radii wind exposure",
        "description": "Nonzero ADM2 tropical cyclone wind exposure metrics from a parametric best-track wind model and complementary IBTrACS wind-radii bands.",
        "primary_key": ["ADM2_ID", "STORM_ID"],
        "columns": [
            "ADM2_ID",
            "STORM_ID",
            "LOCAL_DATETIME_STORM_CLOSEST",
            "LOCAL_DATETIME_MAX_WIND",
            "STORM_DIST_KM",
            "VMAX_SUST_MS",
            "SUST_DUR_MINUTES",
            "VMAX_GUST_MS",
            "GUST_DUR_MINUTES",
            "WIND_RADII_VMAX_SUST_MS",
            "WIND_RADII_SUST_DUR_MINUTES",
        ],
    },
    {
        "id": "wind_storm_metadata",
        "path_pattern": "02_wind/storm_metadata/YYYY.parquet",
        "file_type": "yearly parquet",
        "grain": "one row per storm evaluated by the wind workflow",
        "description": "Storm names, ATCF identifiers, and UTC genesis dates for evaluated wind-table storms.",
        "primary_key": ["STORM_ID"],
        "columns": ["STORM_ID", "STORM_NAME", "USA_ATCF_ID", "STORM_GENESIS_DATE_UTC"],
    },
    {
        "id": "wind_zero_pairs",
        "path_pattern": "02_wind/zero_pairs/YYYY.parquet",
        "file_type": "yearly parquet",
        "grain": "one row per ADM2-storm pair with zero best-track and zero wind-radii wind exposure",
        "description": "ADM2-storm pairs evaluated by the wind pipeline where all wind exposure metrics were zero. Kept separately to reduce the size of the nonzero wind exposure table while preserving explicit zeroes.",
        "primary_key": ["ADM2_ID", "STORM_ID"],
        "columns": [
            "ADM2_ID",
            "STORM_ID",
            "LOCAL_DATETIME_STORM_CLOSEST",
            "STORM_DIST_KM",
        ],
    },
    {
        "id": "wind_excluded_storms",
        "path_pattern": "02_wind/excluded_storms/YYYY.parquet",
        "file_type": "yearly parquet",
        "grain": "one row per IBTrACS storm excluded from all final wind products",
        "description": "IBTrACS storms excluded from final wind products because fewer than two observations contain every field required by the parametric best-track wind workflow.",
        "primary_key": ["STORM_ID"],
        "columns": ["STORM_ID", "STORM_NAME", "STORM_GENESIS_DATE_UTC"],
    },
    {
        "id": "flood",
        "path_pattern": "03_flood/YYYY.parquet",
        "file_type": "yearly parquet",
        "grain": "one row per intersecting ADM2-flood event pair",
        "description": "Flood exposure metrics by ADM2 and flood event. Flood events are assigned to the year of their start date and retained as whole events even if the end date spills into the next year.",
        "primary_key": ["ADM2_ID", "FLOOD_ID"],
        "columns": [
            "ADM2_ID",
            "FLOOD_ID",
            "FLOOD_START_DATE",
            "FLOOD_END_DATE",
            "PROP_FLOODED_AREA",
            "PROP_FLOODED_POP",
            "FLOODED_POP_CENTROID",
        ],
    },
    {
        "id": "precipitation",
        "path_pattern": "04_precip/YYYY.parquet",
        "file_type": "yearly parquet",
        "grain": "one row per ADM2 local calendar date",
        "description": "Daily local-date precipitation totals by ADM2 from ERA5-Land total precipitation, de-accumulated to hourly values, area-weighted to ADM2 polygons, converted to millimeters, and summed by local date. ADM2s entirely inside the ERA5-Land land-sea mask use the nearest ERA5 0.25 degree cell instead.",
        "primary_key": ["ADM2_ID", "LOCAL_DATE"],
        "columns": ["ADM2_ID", "LOCAL_DATE", "PRECIP_MM"],
    },
    {
        "id": "storm_tracks",
        "path_pattern": "02_wind/storm_tracks/YYYY.parquet",
        "file_type": "yearly parquet",
        "grain": "one row per evaluated storm per raw best-track observation time",
        "description": "Raw approximately 3-hourly IBTrACS best-track observations for storms evaluated by the wind workflow. Storms are assigned to yearly files by UTC genesis year, not by IBTrACS SEASON.",
        "primary_key": ["STORM_ID", "ISO_TIME"],
        "columns": [
            "STORM_ID",
            "ISO_TIME",
            "LAT",
            "LON",
            "USA_WIND",
            "USA_PRES",
            "USA_STATUS",
            "USA_RMW",
            "BASIN",
            "SEASON",
        ],
    },
    {
        "id": "adm2_geometry",
        "path_pattern": "metadata/adm2_geometry.parquet",
        "file_type": "GeoParquet",
        "grain": "one row per ADM2 administrative unit",
        "description": "Full-resolution geoBoundaries CGAZ ADM2 geometry as OGC GeoParquet 1.0.0/WKB, EPSG:4326, written with geopandas. Published in the historical dataset only.",
        "primary_key": ["ADM2_ID"],
        "columns": ["ADM2_ID", "geometry"],
    },
    {
        "id": "adm2_geometry_simplified",
        "path_pattern": "metadata/adm2_geometry_simplified.parquet",
        "file_type": "GeoParquet",
        "grain": "one row per ADM2 administrative unit",
        "description": "Simplified geoBoundaries CGAZ ADM2 geometry as OGC GeoParquet 1.0.0/WKB, EPSG:4326, written with geopandas. Simplified with sf::st_simplify(dTolerance = 0.02 decimal degrees, preserveTopology = TRUE), then repaired with sf::st_make_valid() if needed. Published in the historical dataset only.",
        "primary_key": ["ADM2_ID"],
        "columns": ["ADM2_ID", "geometry"],
    },
]


RAW_SOURCES = {
    "ghsl_population": {
        "name": "GHS-POP, Global Human Settlement Layer population grids",
        "provider": "European Commission Joint Research Centre",
        "version_or_release": "GHS_POP_GLOBE_R2023A, 30 arc-second, WGS84, V1-0",
        "url_template": "https://jeodpp.jrc.ec.europa.eu/ftp/jrc-opendata/GHSL/GHS_POP_GLOBE_R2023A/GHS_POP_E{year}_GLOBE_R2023A_4326_30ss/V1-0/GHS_POP_E{year}_GLOBE_R2023A_4326_30ss_V1_0.zip",
        "pipeline_reference": "src/helpers/download/ghsl_pop.sh; src/helpers/pop_and_adm2/a_interpolate_pop_rasters.R; src/helpers/pop_and_adm2/b_process_pop_data_by_adm2.R; src/helpers/pop_and_adm2/c_calc_pop_centroids.R",
    },
    "geoboundaries_adm2": {
        "name": "geoBoundaries CGAZ ADM2 boundaries",
        "provider": "William & Mary geoLab geoBoundaries",
        "url": "https://github.com/wmgeolab/geoBoundaries/raw/main/releaseData/CGAZ/geoBoundariesCGAZ_ADM2.geojson",
        "pipeline_reference": "src/00_download_raw_data.sh; src/helpers/pop_and_adm2/b_process_pop_data_by_adm2.R; src/helpers/pop_and_adm2/c_calc_pop_centroids.R; src/helpers/pop_and_adm2/e_process_adm2_metadata.R",
    },
    "who_regions": {
        "name": "World regions according to WHO",
        "provider": "Our World in Data grapher",
        "url": "https://ourworldindata.org/grapher/who-regions.csv?v=1&csvType=full&useColumnShortNames=false",
        "pipeline_reference": "src/00_download_raw_data.sh; src/helpers/pop_and_adm2/e_process_adm2_metadata.R",
    },
    "timezonefinder": {
        "name": "timezonefinder IANA timezone lookup",
        "provider": "timezonefinder Python package",
        "pipeline_reference": "src/helpers/pop_and_adm2/d_append_timezones.py",
    },
    "ibtracs": {
        "name": "International Best Track Archive for Climate Stewardship (IBTrACS)",
        "provider": "NOAA National Centers for Environmental Information",
        "version_or_release": "v04r01, CSV access file ibtracs.since1980.list.v04r01.csv",
        "url": "https://www.ncei.noaa.gov/data/international-best-track-archive-for-climate-stewardship-ibtracs/v04r01/access/csv/ibtracs.since1980.list.v04r01.csv",
        "pipeline_reference": "src/helpers/download/ibtracs.sh; src/helpers/wind/a_gen_best_track_data.R; src/helpers/wind/b_gen_wind_radii_data.R; src/helpers/wind/c_finalize_wind_data.py; src/helpers/wind/d_audit_excluded_storms.R",
    },
    "stormwindmodel": {
        "name": "stormwindmodel parametric wind model",
        "provider": "geanders/stormwindmodel R package",
        "pipeline_reference": "src/helpers/wind/a_gen_best_track_data.R; .stormwindmodel_sha",
    },
    "groundsource_flood": {
        "name": "Groundsource flood polygons",
        "provider": "Groundsource dataset on Zenodo",
        "url": "https://zenodo.org/records/18647054/files/groundsource_2026.parquet",
        "pipeline_reference": "src/00_download_raw_data.sh; src/03_process_flood_data.py",
    },
    "era5_land_precip": {
        "name": "ERA5-Land total precipitation",
        "provider": "Copernicus Climate Data Store",
        "dataset": "reanalysis-era5-land",
        "variable": "total_precipitation",
        "pipeline_reference": "src/helpers/precip/e_download_precip_data.py; src/helpers/precip/f_extract_precip_by_adm2.R; src/helpers/precip/g_gen_hourly_precip_data_per_year.R; src/helpers/precip/h_finalize_precip_data.py",
    },
    "era5_precip": {
        "name": "ERA5 total precipitation (point time series)",
        "provider": "Copernicus Climate Data Store",
        "dataset": "reanalysis-era5-single-levels-timeseries",
        "variable": "total_precipitation",
        "pipeline_reference": "src/helpers/precip/i_derive_era5land_mask.R; src/helpers/precip/j_check_mask_integrity.py; src/helpers/precip/k_download_era5_backup.py; src/helpers/precip/h_finalize_precip_data.py",
    },
}


def _parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Write the finalized G-TROPIC JSON codebook."
    )
    parser.add_argument(
        "--data-dir",
        type=Path,
        default=DEFAULT_DATA_DIR,
        help="Final data directory to describe (default: data/final).",
    )
    parser.add_argument(
        "--output-path",
        type=Path,
        default=None,
        help="Codebook path (default: DATA_DIR/metadata/codebook.json).",
    )
    return parser.parse_args()


def _yearly_files(data_dir: Path, path_pattern: str) -> list[Path]:
    directory = data_dir / Path(path_pattern).parent
    if not directory.exists():
        return []
    return sorted(
        path
        for path in directory.glob("*.parquet")
        if YEAR_FILE_RE.fullmatch(path.name)
    )


def _years_available(files: list[Path]) -> dict[str, int] | None:
    if not files:
        return None
    years = [int(path.stem) for path in files]
    return {"min": min(years), "max": max(years), "count": len(years)}


def _validate_schema(path: Path, expected_columns: list[str]) -> None:
    actual_columns = pq.read_schema(path).names
    if actual_columns != expected_columns:
        raise ValueError(
            f"Unexpected schema in {path}: expected {expected_columns}, got "
            f"{actual_columns}"
        )


def _dataset_entry(spec: dict, data_dir: Path) -> dict:
    is_yearly = "YYYY.parquet" in spec["path_pattern"]
    if is_yearly:
        files = _yearly_files(data_dir, spec["path_pattern"])
        years_available = _years_available(files)
    else:
        files = [data_dir / spec["path_pattern"]]
        years_available = None

    for path in files:
        if not path.exists():
            logging.warning("Expected dataset file is absent: %s", path)
            continue
        _validate_schema(path, spec["columns"])

    return {
        "id": spec["id"],
        "path_pattern": spec["path_pattern"],
        "file_type": spec["file_type"],
        "grain": spec["grain"],
        "years_available": years_available,
        "description": spec["description"],
        "primary_key": deepcopy(spec["primary_key"]),
        "columns": [
            {"name": name, **deepcopy(COLUMN_METADATA[name])}
            for name in spec["columns"]
        ],
    }


def build_codebook(data_dir: Path) -> dict:
    """Build a codebook with coverage discovered from final parquet files."""
    datasets = [_dataset_entry(spec, data_dir) for spec in DATASET_SPECS]
    return {
        "codebook_version": CODEBOOK_VERSION,
        "format": "json",
        "created_for": "G-TROPIC",
        "read_in_r": "jsonlite::fromJSON('metadata/codebook.json', simplifyVector = FALSE)",
        "notes": [
            "All yearly parquet files are gzip-compressed parquet files named YYYY.parquet.",
            "ADM2_ID is the stable join key across all tables and corresponds to geoBoundaries shapeID.",
            "Local dates and datetimes use each ADM2 population-weighted centroid timezone when available; missing or invalid timezones may fall back to UTC in pipeline steps that require local time.",
            "Rows are emitted only for observed or computed records in each table. For example, wind zero_pairs stores ADM2-storm pairs with zero wind exposure separately from nonzero wind exposures.",
            "Storm-keyed rows are assigned to yearly files by the storm genesis year, defined as the UTC calendar year of min(ibtracs.ISO_TIME) for each STORM_ID. Do not key these files on IBTrACS SEASON.",
            "Longitudes in 02_wind/storm_tracks/YYYY.parquet are stored in the -180 to 180 convention. Tracks crossing the antimeridian may need to be split by consumers before drawing lines on a map.",
            "02_wind/storm_tracks/YYYY.parquet contains raw approximately 3-hourly IBTrACS best-track observations. STORM_DIST_KM in wind exposure tables is computed from an internal 15-minute interpolated track, so recomputing distances from storm_tracks will not exactly reproduce STORM_DIST_KM.",
            "For wind tables, absence of an ADM2_ID/STORM_ID pair from both exposures and zero_pairs means the pair is genuinely missing from evaluated output, not a zero exposure.",
            "All files under metadata/ are published only in the historical dataset. Current-year Dataverse datasets do not carry a metadata/ directory and point users to the historical DOI for metadata.",
        ],
        "raw_sources": deepcopy(RAW_SOURCES),
        "datasets": datasets,
    }


def _write_json(codebook: dict, output_path: Path) -> None:
    output_path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(
        mode="w", encoding="utf-8", dir=output_path.parent, delete=False
    ) as handle:
        json.dump(codebook, handle, indent=2)
        handle.write("\n")
        temporary_path = Path(handle.name)
    os.replace(temporary_path, output_path)


def main() -> int:
    init_logging("06")
    args = _parse_args()
    data_dir = args.data_dir.resolve()
    output_path = (
        args.output_path.resolve()
        if args.output_path
        else data_dir / "metadata" / "codebook.json"
    )
    if not data_dir.exists():
        logging.error("Data directory does not exist: %s", data_dir)
        return 1

    logging.info("Building codebook from finalized files under %s", data_dir)
    try:
        codebook = build_codebook(data_dir)
        _write_json(codebook, output_path)
    except (OSError, ValueError) as error:
        logging.error("Could not write codebook: %s", error)
        return 1

    logging.info(
        "Wrote codebook with %d dataset entries to %s", len(DATASET_SPECS), output_path
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
