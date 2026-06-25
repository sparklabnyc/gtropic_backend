#!/usr/bin/env bash
# =============================================================================
# Download raw data needed for G-TROPIC
# =============================================================================
set -euo pipefail

# Move to the repo root regardless of where this script is called from
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

# Read in logging config
LOGGING_CONFIG="logging_config.json"
INFO_LEVEL_EMOJI=$(jq -r '.level_emojis.info' "$LOGGING_CONFIG")
TIME_FORMAT=$(jq -r '.time_format' "$LOGGING_CONFIG")
TZ=$(jq -r '.time_zone' "$LOGGING_CONFIG")
export TZ

# Define logging fn
log() { echo "$(date +"$TIME_FORMAT") $INFO_LEVEL_EMOJI [00] $*"; }

# Helper fn to print pretty headers
print_header() {
    local text=" $1 "
    local char="${2:-=}"
    local pad=$(( (80 - ${#text}) / 2 ))
    printf "%s $INFO_LEVEL_EMOJI [00]" "$(date +"$TIME_FORMAT")"
    printf '%*s' "$pad" '' | tr ' ' "$char"
    printf '%s' "$text"
    printf '%*s\n' $(( 80 - pad - ${#text} )) '' | tr ' ' "$char"
}

# GHSL population anchors are every five years. Provisional anchors should stay
# in GHSL_PROVISIONAL_YEARS until the upstream source finalizes them.
GHSL_FIRST_ANCHOR_YEAR=1980
GHSL_LAST_ANCHOR_YEAR=2030
GHSL_ANCHOR_STEP=5
GHSL_PROVISIONAL_YEARS=(2025 2030)

IBTRACS_FILE="ibtracs.since1980.list.v04r01.csv"
IBTRACS_URL="https://www.ncei.noaa.gov/data/international-best-track-archive-for-climate-stewardship-ibtracs/v04r01/access/csv/${IBTRACS_FILE}"

if [[ -z "${PYTHON_BIN:-}" ]]; then
    if command -v python > /dev/null 2>&1; then
        PYTHON_BIN=python
    elif command -v python3 > /dev/null 2>&1; then
        PYTHON_BIN=python3
    else
        PYTHON_BIN=python
    fi
fi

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

    from files_differ import files_differ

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

remove_year_files_from_dir() {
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
    local loss_summary="${REPO_ROOT}/data/intermediate/02_pop_data_loss/all_years_loss.csv"

    log " * GHSL provisional data changed; deleting downstream files for years >= ${from_year}."
    remove_year_files_from_dir "${REPO_ROOT}/data/intermediate/01_interpolated_pop_data" ".tif" "$from_year"
    remove_year_files_from_dir "${REPO_ROOT}/data/intermediate/02_pop_data_by_adm2" ".csv" "$from_year"
    remove_year_files_from_dir "${REPO_ROOT}/data/intermediate/02_pop_data_loss" ".csv" "$from_year"
    remove_year_files_from_dir "${REPO_ROOT}/data/intermediate/03_pop_centroids" ".csv" "$from_year"
    remove_year_files_from_dir "${REPO_ROOT}/data/final/04_wind_exposure_data" ".parquet" "$from_year"
    remove_year_files_from_dir "${REPO_ROOT}/data/final/05_wr_wind_exposure_data" ".parquet" "$from_year"
    remove_year_files_from_dir "${REPO_ROOT}/data/final/flood" ".parquet" "$from_year"

    if [[ -f "$loss_summary" ]]; then
        rm -f "$loss_summary"
        log " * Removed ${loss_summary#"${REPO_ROOT}"/}."
    fi
}

download_ibtracs_to_dir() {
    local dest_dir="$1"

    curl -L -o "${dest_dir}/${IBTRACS_FILE}" "$IBTRACS_URL" >> "$IBTRACS_LOG" 2>&1
}

ibtracs_changed_years() {
    local old_file="$1"
    local new_file="$2"
    local output_file="$3"

    "$PYTHON_BIN" - "$old_file" "$new_file" > "$output_file" 2>> "$IBTRACS_LOG" <<'PY'
import csv
import sys
from collections import Counter, defaultdict
from pathlib import Path


def iso_year(value):
    value = (value or "").strip()
    if len(value) >= 4 and value[:4].isdigit():
        return int(value[:4])
    return None


def read_ibtracs(path):
    with Path(path).open(newline="", encoding="utf-8-sig") as fh:
        reader = csv.DictReader(fh)
        fieldnames = tuple(reader.fieldnames or ())
        units_row = next(reader, None)
        rows = [row for row in reader]

    rows_by_sid = defaultdict(list)
    for row in rows:
        sid = (row.get("SID") or "").strip()
        if sid:
            rows_by_sid[sid].append(row)

    return fieldnames, units_row, rows_by_sid


def row_key(row, fieldnames):
    return tuple((field, row.get(field, "")) for field in fieldnames)


def start_year(rows):
    years = [iso_year(row.get("ISO_TIME")) for row in rows]
    years = [year for year in years if year is not None]
    return min(years) if years else None


def observation_years(rows):
    return {year for year in (iso_year(row.get("ISO_TIME")) for row in rows) if year is not None}


def all_start_years(rows_by_sid):
    return {year for year in (start_year(rows) for rows in rows_by_sid.values()) if year is not None}


def all_observation_years(rows_by_sid):
    years = set()
    for rows in rows_by_sid.values():
        years.update(observation_years(rows))
    return years


old_fields, old_units, old_by_sid = read_ibtracs(sys.argv[1])
new_fields, new_units, new_by_sid = read_ibtracs(sys.argv[2])

best_track_years = set()
wind_radii_years = set()

if old_fields != new_fields or old_units != new_units:
    # A schema or units-row change can affect parsing broadly; invalidate all
    # years represented in either file rather than guessing narrower impacts.
    best_track_years.update(all_start_years(old_by_sid))
    best_track_years.update(all_start_years(new_by_sid))
    wind_radii_years.update(all_observation_years(old_by_sid))
    wind_radii_years.update(all_observation_years(new_by_sid))
else:
    all_sids = set(old_by_sid) | set(new_by_sid)
    for sid in all_sids:
        old_rows = old_by_sid.get(sid, [])
        new_rows = new_by_sid.get(sid, [])
        old_counter = Counter(row_key(row, old_fields) for row in old_rows)
        new_counter = Counter(row_key(row, new_fields) for row in new_rows)

        if old_counter == new_counter:
            continue

        old_start_year = start_year(old_rows)
        new_start_year = start_year(new_rows)
        if old_start_year is not None:
            best_track_years.add(old_start_year)
        if new_start_year is not None:
            best_track_years.add(new_start_year)

        changed_old_rows = old_counter - new_counter
        changed_new_rows = new_counter - old_counter
        for row_counter in (changed_old_rows, changed_new_rows):
            for row_tuple in row_counter:
                row = dict(row_tuple)
                year = iso_year(row.get("ISO_TIME"))
                if year is not None:
                    wind_radii_years.add(year)

if not best_track_years and not wind_radii_years:
    # The raw file changed but no row-level impact was identifiable. The safest
    # fallback is to invalidate all represented years.
    best_track_years.update(all_start_years(old_by_sid))
    best_track_years.update(all_start_years(new_by_sid))
    wind_radii_years.update(all_observation_years(old_by_sid))
    wind_radii_years.update(all_observation_years(new_by_sid))

print("BT04 " + " ".join(str(year) for year in sorted(best_track_years)))
print("WR05 " + " ".join(str(year) for year in sorted(wind_radii_years)))
PY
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
            BT04) read -r -a IBTRACS_BT04_CHANGED_YEARS <<< "$years" ;;
            WR05) read -r -a IBTRACS_WR05_CHANGED_YEARS <<< "$years" ;;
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
        log " * IBTrACS changed years for data/final/04: ${IBTRACS_BT04_CHANGED_YEARS[*]}"
        remove_year_files_by_list \
            "${REPO_ROOT}/data/final/04_wind_exposure_data" \
            ".parquet" \
            "${IBTRACS_BT04_CHANGED_YEARS[@]}"
    else
        log " * IBTrACS changed years for data/final/04: none"
    fi

    if [[ "${#IBTRACS_WR05_CHANGED_YEARS[@]}" -gt 0 ]]; then
        log " * IBTrACS changed years for data/final/05: ${IBTRACS_WR05_CHANGED_YEARS[*]}"
        remove_year_files_by_list \
            "${REPO_ROOT}/data/final/05_wr_wind_exposure_data" \
            ".parquet" \
            "${IBTRACS_WR05_CHANGED_YEARS[@]}"
    else
        log " * IBTrACS changed years for data/final/05: none"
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

print_header "Beginning G-TROPIC Raw Data Download" "-"

# Create data dirs if needed & move to raw dir
mkdir -p data/raw/GHSL_POP data/intermediate data/final
log " * Find downloaded raw data files in: data/raw/"
log " * Also made data/intermediate/ and data/final/ if they didn't already exist"
print_header "Step 1/5: Downloading GHSL population data" "-"

cd "$REPO_ROOT/data/raw/GHSL_POP"

# Set up GHSL pop data download log
LOG="${REPO_ROOT}/data/raw/GHSL_POP/download.log"
: >> "$LOG"
log " * GHSL population data files will be saved to: data/raw/GHSL_POP/"
log " * The curl and unzip output is logged at: data/raw/GHSL_POP/download.log"

GHSL_PROVISIONAL_CHANGED=0

for YEAR in $(seq "$GHSL_FIRST_ANCHOR_YEAR" "$GHSL_ANCHOR_STEP" "$GHSL_LAST_ANCHOR_YEAR"); do
    TIF=$(ghsl_tif_name "$YEAR")

    if is_provisional_ghsl_year "$YEAR"; then
        if download_provisional_ghsl_year "$YEAR"; then
            GHSL_PROVISIONAL_CHANGED=1
        else
            STATUS=$?
            [[ "$STATUS" -eq 1 ]] || exit "$STATUS"
        fi
        continue
    fi

    if [[ -f "$TIF" ]]; then
        log " * Skipped ${YEAR} (${TIF} already exists)."
        continue
    fi

    log " * Downloading ${YEAR}..."
    download_ghsl_year_to_dir "$YEAR" "."
done

if [[ "$GHSL_PROVISIONAL_CHANGED" -eq 1 ]]; then
    GHSL_CLEANUP_FROM_YEAR=$(ghsl_cleanup_from_year)
    cleanup_ghsl_downstream_files "$GHSL_CLEANUP_FROM_YEAR"
fi

print_header "Step 2/5: Downloading geoBoundaries data" "-"
cd "$REPO_ROOT/data/raw"

if [[ -f "geoBoundariesCGAZ_ADM2.geojson" ]]; then
    log " * Skipping (data/raw/geoBoundariesCGAZ_ADM2.geojson already exists)."
else
    curl -L -O https://github.com/wmgeolab/geoBoundaries/raw/main/releaseData/CGAZ/geoBoundariesCGAZ_ADM2.geojson
fi

print_header "Step 3/5: Downloading IBTrACS data" "-"
cd "$REPO_ROOT/data/raw"

IBTRACS_LOG="${REPO_ROOT}/data/raw/ibtracs_download.log"
: >> "$IBTRACS_LOG"
log " * IBTrACS curl output is logged at: data/raw/ibtracs_download.log"
update_ibtracs_data

print_header "Step 4/5: Downloading WHO regions data" "-"
cd "$REPO_ROOT/data/raw"

if [[ -f "who-regions.csv" ]]; then
    log " * Skipping (data/raw/who-regions.csv already exists)."
else
    curl -L -O "https://ourworldindata.org/grapher/who-regions.csv?v=1&csvType=full&useColumnShortNames=false"
fi

print_header "Step 5/5: Downloading Groundsource flood data" "-"
cd "$REPO_ROOT/data/raw"

if [[ -f "groundsource_2026.parquet" ]]; then
    log " * Skipping (data/raw/groundsource_2026.parquet already exists)."
else
    curl -L -O "https://zenodo.org/records/18647054/files/groundsource_2026.parquet"
fi

cd "$REPO_ROOT"
print_header "All downloads completed. Goodbye!" "-"
