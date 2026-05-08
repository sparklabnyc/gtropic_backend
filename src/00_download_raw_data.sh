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

print_header "Beginning G-TROPIC Raw Data Download" "-"

# Create data dirs if needed & move to raw dir
mkdir -p data/raw/GHSL_POP data/intermediate data/final
log " * Find downloaded raw data files in: data/raw/"
log " * Also made data/intermediate/ and data/final/ if they didn't already exist"
print_header "Step 1/4: Downloading GHSL population data" "-"

cd "$REPO_ROOT/data/raw/GHSL_POP"

# Set up GHSL pop data download log
LOG="${REPO_ROOT}/data/raw/GHSL_POP/download.log"
: >> "$LOG"
log " * GHSL population data files will be saved to: data/raw/GHSL_POP/"
log " * The curl and unzip output is logged at: data/raw/GHSL_POP/download.log"

for YEAR in $(seq 1980 5 2020); do
    TIF="GHS_POP_E${YEAR}_GLOBE_R2023A_4326_30ss_V1_0.tif"
    ZIP="GHS_POP_E${YEAR}_GLOBE_R2023A_4326_30ss_V1_0.zip"
    URL="https://jeodpp.jrc.ec.europa.eu/ftp/jrc-opendata/GHSL/GHS_POP_GLOBE_R2023A/GHS_POP_E${YEAR}_GLOBE_R2023A_4326_30ss/V1-0/${ZIP}"

    if [[ -f "$TIF" ]]; then
        log " * Skipped ${YEAR} (${TIF} already exists)."
        continue
    fi

    log " * Downloading ${YEAR}..."
    curl -L -O "$URL" >> "$LOG" 2>&1
    unzip -o "$ZIP" >> "$LOG" 2>&1
    rm "$ZIP"
    find . -maxdepth 1 ! -name "*.tif" -type f -delete
done

print_header "Step 2/4: Downloading geoBoundaries data" "-"
cd "$REPO_ROOT/data/raw"

if [[ -f "geoBoundariesCGAZ_ADM2.geojson" ]]; then
    log " * Skipping (data/raw/geoBoundariesCGAZ_ADM2.geojson already exists)."
else
    curl -L -O https://github.com/wmgeolab/geoBoundaries/raw/main/releaseData/CGAZ/geoBoundariesCGAZ_ADM2.geojson
fi

print_header "Step 3/4: Downloading IBTrACS data" "-"
cd "$REPO_ROOT/data/raw"

if [[ -f "ibtracs.since1980.list.v04r01.csv" ]]; then
    log " * Skipping (data/raw/ibtracs.since1980.list.v04r01.csv already exists)."
else
    curl -L -O https://www.ncei.noaa.gov/data/international-best-track-archive-for-climate-stewardship-ibtracs/v04r01/access/csv/ibtracs.since1980.list.v04r01.csv
fi

print_header "Step 4/4: Downloading WHO regions data" "-"
cd "$REPO_ROOT/data/raw"

if [[ -f "who-regions.csv" ]]; then
    log " * Skipping (data/raw/who-regions.csv already exists)."
else
    curl -L -O "https://ourworldindata.org/grapher/who-regions.csv?v=1&csvType=full&useColumnShortNames=false"
fi

print_header "Step 6/4: Downloading Groundsource flood data" "-"
cd "$REPO_ROOT/data/raw"

if [[ -f "groundsource_2026.parquet" ]]; then
    log " * Skipping (data/raw/groundsource_2026.parquet already exists)."
else
    curl -L -O "https://zenodo.org/records/18647054/files/groundsource_2026.parquet"
fi

cd "$REPO_ROOT"
print_header "All downloads completed. Goodbye!" "-"
