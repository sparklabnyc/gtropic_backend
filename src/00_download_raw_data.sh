#!/usr/bin/env bash
# =============================================================================
# Download raw data needed for G-TROPIC
# =============================================================================
set -euo pipefail

# Move to the repo root regardless of where this script is called from
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"
export PYTHONPATH="${REPO_ROOT}/src${PYTHONPATH:+:${PYTHONPATH}}"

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

if [[ -z "${PYTHON_BIN:-}" ]]; then
    if command -v python > /dev/null 2>&1; then
        PYTHON_BIN=python
    elif command -v python3 > /dev/null 2>&1; then
        PYTHON_BIN=python3
    else
        PYTHON_BIN=python
    fi
fi

# shellcheck disable=SC1091
source "${REPO_ROOT}/src/helpers/download/ghsl_pop.sh"
# shellcheck disable=SC1091
source "${REPO_ROOT}/src/helpers/download/ibtracs.sh"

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
download_ghsl_population_data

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
