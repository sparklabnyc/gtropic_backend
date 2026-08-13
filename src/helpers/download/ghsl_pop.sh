#!/usr/bin/env bash
# GHSL population download helpers for 00_download_raw_data.sh.
# Expected globals: REPO_ROOT, PYTHON_BIN, LOG, and log().
# shellcheck disable=SC2154

# GHSL population anchors are every five years. Provisional anchors should stay
# in GHSL_PROVISIONAL_YEARS until the upstream source finalizes them.
GHSL_FIRST_ANCHOR_YEAR=1980
GHSL_LAST_ANCHOR_YEAR=2030
GHSL_ANCHOR_STEP=5
GHSL_PROVISIONAL_YEARS=(2025 2030)

ghsl_tif_name() {
    local year="$1"
    printf 'GHS_POP_E%s_GLOBE_R2023A_4326_30ss_V1_0.tif' "$year"
}

ghsl_zip_name() {
    local year="$1"
    printf 'GHS_POP_E%s_GLOBE_R2023A_4326_30ss_V1_0.zip' "$year"
}

ghsl_url() {
    local year="$1"
    local zip
    zip=$(ghsl_zip_name "$year")
    printf 'https://jeodpp.jrc.ec.europa.eu/ftp/jrc-opendata/GHSL/GHS_POP_GLOBE_R2023A/GHS_POP_E%s_GLOBE_R2023A_4326_30ss/V1-0/%s' "$year" "$zip"
}

is_provisional_ghsl_year() {
    local year="$1"
    local provisional_year

    for provisional_year in "${GHSL_PROVISIONAL_YEARS[@]}"; do
        [[ "$year" == "$provisional_year" ]] && return 0
    done

    return 1
}

ghsl_cleanup_from_year() {
    local min_year=""
    local provisional_year

    for provisional_year in "${GHSL_PROVISIONAL_YEARS[@]}"; do
        if [[ -z "$min_year" || "$provisional_year" -lt "$min_year" ]]; then
            min_year="$provisional_year"
        fi
    done

    [[ -z "$min_year" ]] && return 1
    printf '%s' $((min_year - GHSL_ANCHOR_STEP + 1))
}

download_ghsl_year_to_dir() {
    local year="$1"
    local dest_dir="$2"
    local zip
    local url

    zip=$(ghsl_zip_name "$year")
    url=$(ghsl_url "$year")

    curl -L -o "${dest_dir}/${zip}" "$url" >> "$LOG" 2>&1
    unzip -o "${dest_dir}/${zip}" -d "$dest_dir" >> "$LOG" 2>&1
    rm "${dest_dir}/${zip}"
    find "$dest_dir" -maxdepth 1 ! -name "*.tif" ! -name "download.log" -type f -delete
}

ghsl_files_differ() {
    local old_file="$1"
    local new_file="$2"

    PYTHONPATH="${REPO_ROOT}/src" "$PYTHON_BIN" - "$old_file" "$new_file" >> "$LOG" 2>&1 <<'PY'
try:
    import sys

    from helpers.files_differ import files_differ

    differ = files_differ(sys.argv[1], sys.argv[2])
except Exception as exc:
    print(f"ERROR comparing GHSL GeoTIFFs: {exc}", file=sys.stderr)
    sys.exit(2)

sys.exit(1 if differ else 0)
PY
}

download_provisional_ghsl_year() {
    local year="$1"
    local tif
    local tmp_dir
    local tmp_tif
    local compare_status

    tif=$(ghsl_tif_name "$year")
    tmp_dir=$(mktemp -d "${REPO_ROOT}/data/raw/GHSL_POP/.ghsl_${year}.XXXXXX")

    log " * Downloading provisional ${year} to a temporary directory..."
    if ! download_ghsl_year_to_dir "$year" "$tmp_dir"; then
        rm -rf "$tmp_dir"
        log " * ERROR: Failed to download provisional ${year}. See data/raw/GHSL_POP/download.log."
        return 2
    fi

    tmp_tif="${tmp_dir}/${tif}"
    if [[ ! -f "$tmp_tif" ]]; then
        log " * ERROR: Expected ${tif} was not found after downloading ${year}."
        rm -rf "$tmp_dir"
        return 2
    fi

    if [[ ! -f "$tif" ]]; then
        mv "$tmp_tif" "$tif"
        rm -rf "$tmp_dir"
        log " * Installed new provisional ${year} (${tif})."
        return 0
    fi

    if ghsl_files_differ "$tif" "$tmp_tif"; then
        rm -rf "$tmp_dir"
        log " * Skipped provisional ${year} (${tif} unchanged)."
        return 1
    else
        compare_status=$?
        if [[ "$compare_status" -eq 1 ]]; then
            mv "$tmp_tif" "$tif"
            rm -rf "$tmp_dir"
            log " * Replaced provisional ${year} (${tif} changed upstream)."
            return 0
        fi

        rm -rf "$tmp_dir"
        log " * ERROR: Failed to compare provisional ${year}. See data/raw/GHSL_POP/download.log."
        return "$compare_status"
    fi
}

ghsl_remove_year_files_from_dir() {
    local dir="$1"
    local suffix="$2"
    local from_year="$3"
    local file
    local base
    local year
    local deleted=0

    [[ -d "$dir" ]] || return 0

    for file in "$dir"/*"$suffix"; do
        [[ -e "$file" ]] || continue

        base=$(basename "$file")
        year="${base%"$suffix"}"
        if [[ "$year" =~ ^[0-9]{4}$ && "$year" -ge "$from_year" ]]; then
            rm -f "$file"
            deleted=$((deleted + 1))
        fi
    done

    log " * Removed ${deleted} file(s) from ${dir#"${REPO_ROOT}"/} for years >= ${from_year}."
}

cleanup_ghsl_downstream_files() {
    local from_year="$1"
    local loss_summary="${REPO_ROOT}/data/intermediate/01_pop/b_pop_data_loss/all_years_loss.csv"

    log " * GHSL provisional data changed; deleting downstream files for years >= ${from_year}."
    ghsl_remove_year_files_from_dir "${REPO_ROOT}/data/intermediate/01_pop/a_interpolated_pop_rasters" ".tif" "$from_year"
    ghsl_remove_year_files_from_dir "${REPO_ROOT}/data/intermediate/01_pop/b_pop_data_by_adm2" ".parquet" "$from_year"
    ghsl_remove_year_files_from_dir "${REPO_ROOT}/data/intermediate/01_pop/b_pop_data_loss" ".csv" "$from_year"
    ghsl_remove_year_files_from_dir "${REPO_ROOT}/data/intermediate/01_pop/c_pop_centroids" ".parquet" "$from_year"
    ghsl_remove_year_files_from_dir "${REPO_ROOT}/data/final/01_pop" ".parquet" "$from_year"
    ghsl_remove_year_files_from_dir "${REPO_ROOT}/data/intermediate/02_wind/a_best_track_data" ".parquet" "$from_year"
    ghsl_remove_year_files_from_dir "${REPO_ROOT}/data/intermediate/02_wind/b_wind_radii_data" ".parquet" "$from_year"
    ghsl_remove_year_files_from_dir "${REPO_ROOT}/data/final/02_wind/exposures" ".parquet" "$from_year"
    ghsl_remove_year_files_from_dir "${REPO_ROOT}/data/final/02_wind/storm_metadata" ".parquet" "$from_year"
    ghsl_remove_year_files_from_dir "${REPO_ROOT}/data/final/02_wind/storm_tracks" ".parquet" "$from_year"
    ghsl_remove_year_files_from_dir "${REPO_ROOT}/data/final/02_wind/zero_pairs" ".parquet" "$from_year"
    ghsl_remove_year_files_from_dir "${REPO_ROOT}/data/final/03_flood" ".parquet" "$from_year"
    ghsl_remove_year_files_from_dir "${REPO_ROOT}/data/final/04_precip" ".parquet" "$from_year"

    if [[ -f "$loss_summary" ]]; then
        rm -f "$loss_summary"
        log " * Removed ${loss_summary#"${REPO_ROOT}"/}."
    fi
}

download_ghsl_population_data() {
    local provisional_changed=0
    local year
    local tif
    local status
    local cleanup_from_year

    for year in $(seq "$GHSL_FIRST_ANCHOR_YEAR" "$GHSL_ANCHOR_STEP" "$GHSL_LAST_ANCHOR_YEAR"); do
        tif=$(ghsl_tif_name "$year")

        if is_provisional_ghsl_year "$year"; then
            if download_provisional_ghsl_year "$year"; then
                provisional_changed=1
            else
                status=$?
                [[ "$status" -eq 1 ]] || return "$status"
            fi
            continue
        fi

        if [[ -f "$tif" ]]; then
            log " * Skipped ${year} (${tif} already exists)."
            continue
        fi

        log " * Downloading ${year}..."
        download_ghsl_year_to_dir "$year" "."
    done

    if [[ "$provisional_changed" -eq 1 ]]; then
        cleanup_from_year=$(ghsl_cleanup_from_year)
        cleanup_ghsl_downstream_files "$cleanup_from_year"
    fi
}
