import hashlib
import json
from pathlib import Path

import pandas as pd
import numpy as np
import pyarrow.parquet as pq
import rasterio
import xarray as xr


def files_differ(old_file: str | Path, new_file: str | Path) -> bool:
    """
    Compare two files by *content* and return True if they differ.

    Timestamps, file names, and file-system metadata are intentionally ignored
    - only payload content matters.

    The comparison strategy is chosen by file extension:

    Non-deterministic binary formats (Parquet, NetCDF, GeoTIFF)
        These embed metadata such as creation timestamps, library versions, and
        compression parameters, so two files with identical data can produce
        different byte sequences.  They are compared by reading their data
        payload directly using a format-aware library.

    Non-deterministic text formats (JSON, GeoJSON)
        Key ordering in JSON objects is not guaranteed, so byte-level or text
        comparison can produce false positives.  These are parsed into Python
        objects and compared structurally.

    Deterministic text formats (CSV, TSV)
        A parsed DataFrame comparison with pandas.

    Everything else
        SHA-256 hash of raw bytes.

    Parameters
    ----------
    old_file : path-like
        The file currently on record (or the last-uploaded local copy).
    new_file : path-like
        The freshly generated file to evaluate.

    Returns
    -------
    bool
        True: content has changed; an upload/replace is warranted.
        False: content is identical; no action needed.
    """
    old_path = Path(old_file)
    new_path = Path(new_file)
    suffix = old_path.suffix.lower()

    if suffix == ".parquet":
        return _parquet_differ(old_path, new_path)
    elif suffix in {".json", ".geojson"}:
        return _json_differ(old_path, new_path)
    elif suffix in {".nc", ".nc4", ".h5", ".hdf5"}:
        return _netcdf_differ(old_path, new_path)
    elif suffix in {".tif", ".tiff"}:
        return _geotiff_differ(old_path, new_path)
    elif suffix in {".csv", ".tsv"}:
        return _csv_differ(old_path, new_path)
    else:
        return _hash_differ(old_path, new_path)


def _parquet_differ(old_path: Path, new_path: Path) -> bool:
    """
    Compare two Parquet files using pyarrow.

    Schema (column names + dtypes) is checked first, then data values after
    sorting both tables into a canonical row order so that a reordered-but-
    identical file does not produce a false positive.
    """
    old_tbl = pq.read_table(old_path)
    new_tbl = pq.read_table(new_path)
    if old_tbl.schema != new_tbl.schema:
        return True
    sort_keys = [(name, "ascending") for name in old_tbl.schema.names]
    return not old_tbl.sort_by(sort_keys).equals(new_tbl.sort_by(sort_keys))


def _json_differ(old_path: Path, new_path: Path) -> bool:
    """
    Compare two JSON or GeoJSON files by parsed structure.

    Key ordering within objects is intentionally ignored; array ordering is
    preserved (as required by the GeoJSON spec for coordinate sequences).
    """
    old_obj = json.loads(old_path.read_text(encoding="utf-8"))
    new_obj = json.loads(new_path.read_text(encoding="utf-8"))
    return old_obj != new_obj


def _netcdf_differ(old_path: Path, new_path: Path) -> bool:
    """
    Compare two NetCDF (or HDF5) files using xarray.

    Only data variable arrays are compared; file-level attributes such as
    history strings, creation timestamps, and library version tags are
    intentionally ignored since they change on every write even when the
    science data is identical.
    """
    with xr.open_dataset(old_path) as old_ds, xr.open_dataset(new_path) as new_ds:
        if set(old_ds.data_vars) != set(new_ds.data_vars):
            return True
        if set(old_ds.coords) != set(new_ds.coords):
            return True
        for var in old_ds.data_vars:
            old_arr = old_ds[var].values
            new_arr = new_ds[var].values
            if old_arr.shape != new_arr.shape:
                return True
            if not np.array_equal(old_arr, new_arr, equal_nan=True):
                return True
        for coord in old_ds.coords:
            old_arr = old_ds[coord].values
            new_arr = new_ds[coord].values
            if not np.array_equal(old_arr, new_arr, equal_nan=True):
                return True
    return False


def _geotiff_differ(old_path: Path, new_path: Path) -> bool:
    """
    Compare two GeoTIFF files using rasterio.

    Pixel data, CRS, affine transform, and nodata value are compared.
    GDAL-level metadata tags (software, creation time, etc.) are ignored.
    """
    with rasterio.open(old_path) as old_r, rasterio.open(new_path) as new_r:
        if old_r.crs != new_r.crs:
            return True
        if old_r.transform != new_r.transform:
            return True
        if old_r.nodata != new_r.nodata:
            return True
        if old_r.count != new_r.count:
            return True
        return not np.array_equal(old_r.read(), new_r.read(), equal_nan=True)


def _csv_differ(old_path: Path, new_path: Path) -> bool:
    """
    Compare two CSV or TSV files by parsed content using pandas.

    Column ordering, quoting style, and line endings are intentionally ignored
    - only the data values and column names matter. Rows are sorted into a
    canonical order before comparison so that a shuffled-but-identical file
    does not produce a false positive.

    dtype inference is applied consistently to both files, so a column of
    all-integer strings will compare equal whether stored as "1" or 1.
    If strict string preservation matters, use _hash_differ instead.
    """
    sep = "\t" if old_path.suffix.lower() == ".tsv" else ","
    old_df = pd.read_csv(old_path, sep=sep)
    new_df = pd.read_csv(new_path, sep=sep)
    if set(old_df.columns) != set(new_df.columns):
        return True
    new_df = new_df[old_df.columns]
    old_df = old_df.sort_values(by=old_df.columns.tolist()).reset_index(drop=True)
    new_df = new_df.sort_values(by=new_df.columns.tolist()).reset_index(drop=True)
    return not old_df.equals(new_df)


def _hash_differ(old_path: Path, new_path: Path) -> bool:
    """Compare two files via SHA-256 hash of their raw bytes."""
    return _sha256(old_path) != _sha256(new_path)


def _sha256(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(65_536), b""):
            h.update(chunk)
    return h.hexdigest()
