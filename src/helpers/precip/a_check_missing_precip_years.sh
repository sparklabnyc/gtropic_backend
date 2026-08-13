#!/usr/bin/env bash
set -u

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
cd "$REPO_ROOT" || exit

LOGGING_CONFIG="${REPO_ROOT}/logging_config.json"
INFO_LEVEL_EMOJI=$(jq -r '.level_emojis.info' "$LOGGING_CONFIG")
TIME_FORMAT=$(jq -r '.time_format' "$LOGGING_CONFIG")
TZ=$(jq -r '.time_zone' "$LOGGING_CONFIG")
export TZ

PRECIP_DIR="${REPO_ROOT}/data/final/04_precip"

log() { echo "$(date +"$TIME_FORMAT") $INFO_LEVEL_EMOJI [4a] $*"; }

CURRENT_YEAR=$(date +%Y)
LAST_YEAR=$((CURRENT_YEAR - 1))
START_YEAR=1980

EXISTING_COUNT=0
MISSING_COUNT=0
MISSING_YEARS=()

for year in $(seq $START_YEAR $LAST_YEAR); do
  if [ -f "${PRECIP_DIR}/${year}.parquet" ]; then
    ((EXISTING_COUNT++))
  else
    MISSING_YEARS+=("$year")
    ((MISSING_COUNT++))
  fi
done

if [ $MISSING_COUNT -eq 0 ]; then
  log "Found $EXISTING_COUNT annual precipitation parquet files"
  exit 0
else
  log "Missing $MISSING_COUNT annual precipitation parquet file(s): ${MISSING_YEARS[*]}"
  exit 1
fi
