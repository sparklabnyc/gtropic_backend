#!/usr/bin/env bash
# IBTrACS download helpers for 00_download_raw_data.sh.
# Expected globals: REPO_ROOT, PYTHON_BIN, IBTRACS_LOG, and log().
# shellcheck disable=SC2154

IBTRACS_FILE="ibtracs.since1980.list.v04r01.csv"
IBTRACS_URL="https://www.ncei.noaa.gov/data/international-best-track-archive-for-climate-stewardship-ibtracs/v04r01/access/csv/${IBTRACS_FILE}"
IBTRACS_CHANGED_YEARS_SCRIPT="${REPO_ROOT}/src/helpers/download/ibtracs_changed_years.py"

download_ibtracs_to_dir() {
    local dest_dir="$1"

    curl -L -o "${dest_dir}/${IBTRACS_FILE}" "$IBTRACS_URL" >> "$IBTRACS_LOG" 2>&1
}

ibtracs_changed_years() {
    local old_file="$1"
    local new_file="$2"
    local output_file="$3"

    "$PYTHON_BIN" "$IBTRACS_CHANGED_YEARS_SCRIPT" "$old_file" "$new_file" \
        > "$output_file" 2>> "$IBTRACS_LOG"
}

parse_ibtracs_changed_years() {
    local changed_years_file="$1"
    local line
    local label
    local years

    IBTRACS_BT04_CHANGED_YEARS=()
    IBTRACS_WR05_CHANGED_YEARS=()

    while IFS= read -r line; do
        label="${line%% *}"
        years="${line#* }"
        [[ "$years" == "$label" ]] && years=""

        case "$label" in
            BT04)
                if [[ -n "$years" ]]; then
                    read -r -a IBTRACS_BT04_CHANGED_YEARS <<< "$years"
                fi
                ;;
            WR05)
                if [[ -n "$years" ]]; then
                    read -r -a IBTRACS_WR05_CHANGED_YEARS <<< "$years"
                fi
                ;;
        esac
    done < "$changed_years_file"
}

remove_year_files_by_list() {
    local dir="$1"
    local suffix="$2"
    local year
    local file
    local deleted=0

    shift 2
    [[ -d "$dir" ]] || return 0

    for year in "$@"; do
        [[ "$year" =~ ^[0-9]{4}$ ]] || continue
        file="${dir}/${year}${suffix}"
        if [[ -f "$file" ]]; then
            rm -f "$file"
            deleted=$((deleted + 1))
        fi
    done

    log " * Removed ${deleted} file(s) from ${dir#"${REPO_ROOT}"/} for changed IBTrACS years."
}

cleanup_ibtracs_downstream_files() {
    if [[ "${#IBTRACS_BT04_CHANGED_YEARS[@]}" -gt 0 ]]; then
        log " * IBTrACS changed years for best-track wind data: ${IBTRACS_BT04_CHANGED_YEARS[*]}"
        remove_year_files_by_list \
            "${REPO_ROOT}/data/intermediate/02_wind/a_best_track_data" \
            ".parquet" \
            "${IBTRACS_BT04_CHANGED_YEARS[@]}"
        remove_year_files_by_list \
            "${REPO_ROOT}/data/final/02_wind/exposures" \
            ".parquet" \
            "${IBTRACS_BT04_CHANGED_YEARS[@]}"
        remove_year_files_by_list \
            "${REPO_ROOT}/data/final/02_wind/storm_metadata" \
            ".parquet" \
            "${IBTRACS_BT04_CHANGED_YEARS[@]}"
        remove_year_files_by_list \
            "${REPO_ROOT}/data/final/02_wind/storm_tracks" \
            ".parquet" \
            "${IBTRACS_BT04_CHANGED_YEARS[@]}"
        remove_year_files_by_list \
            "${REPO_ROOT}/data/final/02_wind/excluded_storms" \
            ".parquet" \
            "${IBTRACS_BT04_CHANGED_YEARS[@]}"
        remove_year_files_by_list \
            "${REPO_ROOT}/data/final/02_wind/zero_pairs" \
            ".parquet" \
            "${IBTRACS_BT04_CHANGED_YEARS[@]}"
    else
        log " * IBTrACS changed years for best-track wind data: none"
    fi

    if [[ "${#IBTRACS_WR05_CHANGED_YEARS[@]}" -gt 0 ]]; then
        log " * IBTrACS changed years for wind-radii data: ${IBTRACS_WR05_CHANGED_YEARS[*]}"
        remove_year_files_by_list \
            "${REPO_ROOT}/data/intermediate/02_wind/b_wind_radii_data" \
            ".parquet" \
            "${IBTRACS_WR05_CHANGED_YEARS[@]}"
        remove_year_files_by_list \
            "${REPO_ROOT}/data/final/02_wind/exposures" \
            ".parquet" \
            "${IBTRACS_WR05_CHANGED_YEARS[@]}"
        remove_year_files_by_list \
            "${REPO_ROOT}/data/final/02_wind/storm_metadata" \
            ".parquet" \
            "${IBTRACS_WR05_CHANGED_YEARS[@]}"
        remove_year_files_by_list \
            "${REPO_ROOT}/data/final/02_wind/zero_pairs" \
            ".parquet" \
            "${IBTRACS_WR05_CHANGED_YEARS[@]}"
    else
        log " * IBTrACS changed years for wind-radii data: none"
    fi
}

update_ibtracs_data() {
    local local_file="${REPO_ROOT}/data/raw/${IBTRACS_FILE}"
    local tmp_dir
    local tmp_file
    local changed_years_file

    tmp_dir=$(mktemp -d "${REPO_ROOT}/data/raw/.ibtracs.XXXXXX")
    changed_years_file=$(mktemp "${REPO_ROOT}/data/raw/.ibtracs_changed_years.XXXXXX")

    log " * Downloading IBTrACS to a temporary directory..."
    if ! download_ibtracs_to_dir "$tmp_dir"; then
        rm -rf "$tmp_dir"
        rm -f "$changed_years_file"
        log " * ERROR: Failed to download IBTrACS. See data/raw/ibtracs_download.log."
        return 2
    fi

    tmp_file="${tmp_dir}/${IBTRACS_FILE}"
    if [[ ! -f "$tmp_file" ]]; then
        rm -rf "$tmp_dir"
        rm -f "$changed_years_file"
        log " * ERROR: Expected ${IBTRACS_FILE} was not found after download."
        return 2
    fi

    if [[ ! -f "$local_file" ]]; then
        mv "$tmp_file" "$local_file"
        rm -rf "$tmp_dir"
        rm -f "$changed_years_file"
        log " * Installed new IBTrACS file (${IBTRACS_FILE})."
        return 0
    fi

    if cmp -s "$local_file" "$tmp_file"; then
        rm -rf "$tmp_dir"
        rm -f "$changed_years_file"
        log " * Skipped IBTrACS (${IBTRACS_FILE} unchanged)."
        return 0
    fi

    if ! ibtracs_changed_years "$local_file" "$tmp_file" "$changed_years_file"; then
        rm -rf "$tmp_dir"
        rm -f "$changed_years_file"
        log " * ERROR: Failed to identify changed IBTrACS years. See data/raw/ibtracs_download.log."
        return 2
    fi

    parse_ibtracs_changed_years "$changed_years_file"
    mv "$tmp_file" "$local_file"
    rm -rf "$tmp_dir"
    rm -f "$changed_years_file"
    log " * Replaced IBTrACS (${IBTRACS_FILE} changed upstream)."
    cleanup_ibtracs_downstream_files
}
