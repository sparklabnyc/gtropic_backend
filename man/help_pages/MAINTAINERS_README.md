# G-TROPIC Maintainer Guide

This repository is designed to maintain the G-TROPIC data products by repeatedly reconciling local pipeline outputs with Harvard Dataverse. A normal scheduled run should be safe to execute up to 3x per week: unchanged source data should produce no meaningful local rebuilds, unchanged final files should not be re-uploaded, and Dataverse should receive new versions only when published file content actually changes.

The pipeline has three operational phases:

1. Data downloading into `data/raw/`
2. Data generation into `data/intermediate/` and `data/final/`
3. Data upload from `data/final/` to Harvard Dataverse

The top-level `run_gtropic_pipeline.sh` runs local generation, validates finalized outputs with `src/05_validate_dataset.py`, writes an updated codebook with `src/06_write_codebook.py`, and then publishes with `src/07_publish_to_hdv.py` only if QA passes.

## Data Downloading

`src/00_download_raw_data.sh` creates `data/raw/`, `data/intermediate/`, and `data/final/` if needed, then downloads or refreshes the raw sources used downstream.

The main raw inputs are:

- GHSL population rasters in `data/raw/GHSL_POP/`
- geoBoundaries ADM2 boundaries in `data/raw/geoBoundariesCGAZ_ADM2.geojson`
- IBTrACS tropical cyclone records in `data/raw/ibtracs.since1980.list.v04r01.csv`
- WHO regions in `data/raw/who-regions.csv`
- Groundsource flood data in `data/raw/groundsource_2026.parquet`
- ERA5-Land precipitation files in `data/raw/era5_precip/`, downloaded later by the precipitation step

Most static files are downloaded once and skipped on later runs if the local file already exists. Two sources have special change-detection behavior because upstream revisions can change previously generated years.

### IBTrACS Updates

`src/helpers/download/ibtracs.sh` always downloads the latest IBTrACS CSV to a temporary directory first. It compares that temporary file to the existing local `data/raw/ibtracs.since1980.list.v04r01.csv`.

If the file is byte-for-byte unchanged, the local file is left alone and downstream wind outputs remain untouched.

If the file changed upstream, the pipeline runs `src/helpers/download/ibtracs_changed_years.py` before replacing the local raw file. That script identifies affected years separately for the two wind-generation pathways:

- `BT04` years affect best-track wind data. A changed storm invalidates the storm start year in the old and/or new file.
- `WR05` years affect wind-radii data. Changed IBTrACS observations invalidate the observation years containing changed rows.

If the IBTrACS schema or units row changes, the script does not try to infer a narrow change set. It invalidates all represented best-track start years and all represented wind-radii observation years. If the raw file changed but no row-level impact can be identified, it also falls back to invalidating all represented years.

After identifying affected years, `ibtracs.sh` replaces the local raw CSV and deletes the matching downstream files:

- `data/intermediate/02_wind/a_best_track_data/YYYY.parquet` for affected best-track years
- `data/intermediate/02_wind/b_wind_radii_data/YYYY.parquet` for affected wind-radii years
- `data/final/02_wind/exposures/YYYY.parquet`
- `data/final/02_wind/storm_metadata/YYYY.parquet`
- `data/final/02_wind/zero_pairs/YYYY.parquet`
- `data/final/02_wind/excluded_storms/YYYY.parquet`

Deleting those outputs is the invalidation mechanism. The later wind-generation step sees the missing year files and regenerates them. Years not affected by the IBTrACS change remain in place and are skipped.

### GHSL Provisional Updates

`src/helpers/download/ghsl_pop.sh` treats GHSL anchor years in `GHSL_PROVISIONAL_YEARS` as mutable. It downloads provisional rasters to a temporary directory and compares the actual GeoTIFF content with the local file using `src/helpers/files_differ.py`.

If a provisional GHSL raster changed, the script deletes population, wind, flood, and precipitation downstream files for years greater than or equal to the first year affected by that provisional anchor. This forces regeneration of all final products whose population denominator, centroid, timezone, or exposure geography may have changed.

### Precipitation Downloads

Precipitation is handled in `src/04_process_precip_data.sh`, not in `src/00_download_raw_data.sh`.

The precipitation step checks for missing daily ERA5-Land NetCDF files, downloads the missing date range with `src/helpers/precip/e_download_precip_data.py`, validates that all 24 requested hours are present, and updates `data/raw/era5_precip/latest_downloaded.txt` as successful dates are downloaded.

The tracker file is used to decide whether hourly and local-daily precipitation parquet files need to be rebuilt. If no new raw precipitation was downloaded, parquet regeneration is skipped except for missing outputs.

## Data Generation

Local final data products are written under `data/final/`. These are the files that `src/07_publish_to_hdv.py` publishes after `src/05_validate_dataset.py` passes.

The current top-level generation order is:

1. `src/01_process_pop_adm2_data.sh`
2. `src/02_process_wind_data.sh`
3. `src/03_process_flood_data.py`
4. `src/04_process_precip_data.sh`

Generation scripts generally use a simple idempotent pattern: if an expected output file already exists, the script skips that year unless an explicit overwrite flag is used or an upstream download step has deleted the output as invalidated.

### Population

`src/01_process_pop_adm2_data.sh` runs the helper scripts in `src/helpers/pop_and_adm2/` in filename order. The population and ADM2 phase produces interpolated population rasters, ADM2 population summaries, ADM2 population centroids, ADM2 lookup metadata, ADM2 geometry metadata, and final population files.

The final public population and ADM2 metadata files are written to:

- `data/final/01_pop/YYYY.parquet`
- `data/final/metadata/adm2.parquet`
- `data/final/metadata/adm2_geometry.parquet`
- `data/final/metadata/adm2_geometry_simplified.parquet`

`src/helpers/pop_and_adm2/e_process_adm2_metadata.R` writes the ADM2 lookup table and both ADM2 geometry files. The simplified geometry uses `sf::st_simplify(dTolerance = 0.02, preserveTopology = TRUE)` with S2 disabled for decimal-degree simplification, then validates geometry and `ADM2_ID` completeness.

`src/helpers/pop_and_adm2/d_append_timezones.py` writes final yearly population files with IANA timezones for each ADM2 population centroid. Existing final files are skipped unless `--overwrite` is used.

### Wind

`src/02_process_wind_data.sh` runs the wind helpers in `src/helpers/wind/` in filename order.

The wind phase uses IBTrACS in two complementary ways:

- `a_gen_best_track_data.R` generates parametric best-track wind exposure inputs for every eligible storm, partitioned by storm genesis year.
- `b_gen_wind_radii_data.R` generates wind-radii-based exposure inputs by year, where radii are available.
- `c_finalize_wind_data.py` merges both pathways and writes final yearly wind products.
- `d_audit_excluded_storms.R` writes yearly lists of storms excluded because they lack two valid best-track observations. Existing yearly files are skipped; the IBTrACS update step deletes affected genesis-year files so they are regenerated on the next wind phase.

The final public wind files are written to:

- `data/final/02_wind/exposures/YYYY.parquet`
- `data/final/02_wind/storm_metadata/YYYY.parquet`
- `data/final/02_wind/zero_pairs/YYYY.parquet`
- `data/final/02_wind/storm_tracks/YYYY.parquet`
- `data/final/02_wind/excluded_storms/YYYY.parquet`

If IBTrACS changes, affected intermediate and final wind files are deleted during the download phase. The next generation phase rebuilds those years. Unaffected years remain present and are skipped.

### Flood

`src/03_process_flood_data.py` generates flood exposure metrics per ADM2 per flood event. It uses Groundsource flood polygons, ADM2 boundaries, and the final yearly population files as denominators.

The final public flood files are written to:

- `data/final/03_flood/YYYY.parquet`

Existing flood outputs are skipped. If population data changes because of a GHSL update, the GHSL download helper deletes affected flood outputs so they are regenerated.

### Precipitation

`src/04_process_precip_data.sh` handles missing-date checks, ERA5-Land download, extraction by ADM2, hourly yearly parquet generation, local-daily finalization, and cleanup of finalized historical daily inputs.

The final public precipitation files are written to:

- `data/final/04_precip/YYYY.parquet`

For the current year, new ERA5-Land downloads cause the current-year hourly parquet and final local-daily parquet to be rebuilt. When the download tracker crosses into a new calendar year, the previous year is also rebuilt/finalized before eligible daily raw/intermediate inputs are cleaned up.

Historical daily precipitation inputs may be deleted after a final yearly parquet exists. The yearly hourly and final parquet files are the durable local artifacts used by later runs.

## Data Upload

`src/07_publish_to_hdv.py` publishes files from `data/final/` to Harvard Dataverse. It maintains two active DOI targets:

- Primary DOI: finalized historical files, plus all `metadata/` files
- Current-year DOI: files named for the current calendar year, excluding `metadata/`

The script discovers every non-hidden file under `data/final/` and partitions files by path:

- Files under `data/final/metadata/` are sent only to the primary historical DOI.
- Files named `YYYY.parquet` for the current calendar year are sent to the current-year DOI.
- All other files are sent to the primary DOI.

By default, only the current-year DOI is updated. The primary DOI is updated only when `--update-historical` is passed.

For each target DOI, uploads are content-aware:

- If the remote dataset does not have the file, the file is uploaded.
- If the remote dataset has the file and content differs, the file is replaced.
- If the remote dataset has the file and content is identical, the file is skipped.

If an upload or replacement times out, `DataverseClient` does not immediately
fail or blindly retry the same POST. Instead it polls the dataset file listing
(`latest` and `draft`) for a reconciliation window, accepts the result if the
file appears unchanged, replaces it if the file appears with different content,
and only then retries the original operation with exponential backoff if the
file is still not visible.

File upload, replacement, reconciliation, and comparison-download requests use a
file-size-derived timeout. By default, the timeout is 30 seconds per 10 MiB
(`10 * 1024 * 1024` bytes), rounded up. For example, a file up to 10 MiB gets a
30-second timeout, a file up to 20 MiB gets 60 seconds, and a file up to 80 MiB
gets 240 seconds. Pass `--timeout-per-10mb SECONDS` to change that base rate.

Content comparison uses `src/helpers/files_differ.py`, which ignores non-substantive file metadata for formats like Parquet, NetCDF, GeoTIFF, and JSON. This prevents harmless regeneration differences, such as embedded creation metadata or row ordering in Parquet, from causing unnecessary Dataverse replacements.

After all file actions for a DOI finish successfully, the script publishes the dataset only if at least one file changed. Current-year publishes use Dataverse minor-version updates. Primary DOI publishes use a major version when a finalized historical year file is promoted or replaced; otherwise they use a minor update.

If a previous run uploaded or replaced files but failed during the final publish
step, a later run may see all draft files as already matching disk and therefore
skip publication. After fixing the underlying publish problem, rerun with
`--publish-draft-datasets` to publish targeted DOI datasets that still have an
unpublished draft even when no file changes are detected. In dry runs, the flag
reports whether each targeted DOI has a draft that would be published.

Datasets are published under the Dataverse default CC0 Public Domain Dedication
waiver (`CC0 1.0`). Newly created current-year datasets include that license in
their creation metadata, and `DataverseClient` also sets `CC0 1.0` on the draft
immediately before publishing. This repairs older draft datasets that were
created before license metadata was added to the automation.

### Year-Rollover Behavior

At the start of a new calendar year, `DataverseClient` ensures that a DOI exists for the new current year. The previous year is no longer considered the current year by the partitioning logic, so its `YYYY.parquet` files route to the primary DOI when `--update-historical` is used.

A typical year-end or early-new-year maintenance run should:

1. Run local generation successfully so the previous year's final files are complete.
2. Run `src/05_validate_dataset.py`, `src/06_write_codebook.py`, and then `src/07_publish_to_hdv.py --update-historical` to upload or replace the newly finalized previous-year files on the primary DOI.
3. Optionally pass `--deaccession-old-year-dois` after confirming the new current-year DOI exists and the previous-year data has been promoted to the primary DOI.

`--deaccession-old-year-dois` deaccessions every DOI in the configured Dataverse collection except the primary DOI and the current calendar year's DOI. This is intended to retire old near-real-time year DOIs after their contents are preserved in the primary historical dataset.

### Stale Remote Files

By default, a remote file that exists in Dataverse but has no corresponding local file under `data/final/` is reported as stale in dry runs but is not deleted.

Use `--delete-stale-remote-files` only when the missing local file is intentionally retired or renamed. This flag deletes remote files in the target DOI that are not present in the local file set for that DOI.

## Usage Guide: `src/07_publish_to_hdv.py`

Run a dry run first whenever changing upload behavior, investigating source-data revisions, or performing year-end promotion:

```bash
python src/07_publish_to_hdv.py --dry-run
```

Default live current-year update:

```bash
python src/07_publish_to_hdv.py
```

Update both the current-year DOI and the primary historical DOI:

```bash
python src/07_publish_to_hdv.py --update-historical
```

Year-end promotion and cleanup planning:

```bash
python src/07_publish_to_hdv.py --dry-run --update-historical --deaccession-old-year-dois
```

Year-end promotion and old DOI deaccession, after reviewing the dry run:

```bash
python src/07_publish_to_hdv.py --update-historical --deaccession-old-year-dois
```

Useful options:

- `--data-dir PATH`: publish a different final-data directory instead of `data/final`.
- `--config PATH`: use a different Dataverse config instead of `dataverse_config.json`.
- `--dry-run`: show upload, replace, skip, stale, and deaccession decisions without mutating Dataverse.
- `--update-historical`: update the primary DOI as well as the current-year DOI.
- `--delete-stale-remote-files`: delete remote files without local counterparts.
- `--deaccession-old-year-dois`: deaccession non-primary, non-current-year DOIs in the collection.
- `--fail-fast`: stop after the first upload/delete failure.
- `--publish-draft-datasets`: publish targeted DOI datasets that have an
  unpublished draft, even if no local file changes are detected.
- `--timeout`: generic per-request timeout for non-file Dataverse requests.
- `--timeout-per-10mb`: file upload/replace/reconciliation timeout base rate,
  in seconds per 10 MiB of local file size (default: 30).
- `--retries`, `--retry-delay`: tune retry count, reconciliation polling, and
  exponential backoff after timeout-style upload/replace failures.

The script requires `data/final/metadata/codebook.json`. File descriptions in Dataverse are derived from that codebook where path patterns match. Files without a matching codebook entry receive a fallback description and emit a warning.

## Long-Term Maintenance Model

For routine 3x/week operation, the expected behavior is:

1. Raw downloads check whether upstream sources have changed.
2. If upstream sources are unchanged, existing generated year files remain in place.
3. Generation scripts skip existing final outputs and create only missing or invalidated files.
4. Publication compares local final files to Dataverse by content.
5. Dataverse gets a new published version only for DOI targets with actual uploaded, replaced, or deleted files.

When a mutable source changes, such as IBTrACS revising historical storms, the repository handles it by invalidating only the downstream years it can identify as affected. Those files are regenerated locally, then `src/07_publish_to_hdv.py` replaces the corresponding Dataverse files because their content differs. Unaffected years are skipped locally and skipped remotely.

Over years, this means the Dataverse repository should converge toward:

- A primary DOI containing stable finalized historical yearly files and metadata.
- One active current-year DOI receiving near-real-time updates during the year.
- Historical corrections incorporated into the primary DOI when source data revisions change past years.
- Old near-real-time year DOIs deaccessioned after their contents are promoted, if maintainers run the deaccession option.

The important operational rule is to let the pipeline's invalidation and content comparison do the work. Avoid manually deleting Dataverse files unless the corresponding local files were intentionally removed or renamed and a dry run with `--delete-stale-remote-files` shows the expected actions.
