#!/bin/bash
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
PRECIP_DIR="${PROJECT_ROOT}/data/processed/precip"

CURRENT_YEAR=$(date +%Y)
LAST_YEAR=$((CURRENT_YEAR - 1))
START_YEAR=1980

EXISTING_COUNT=0
MISSING_COUNT=0
MISSING_YEARS=()

for year in $(seq $START_YEAR $LAST_YEAR); do
  if [ -f "${PRECIP_DIR}/${year}/precip_${year}.parquet" ]; then
    ((EXISTING_COUNT++))
  else
    MISSING_YEARS+=("$year")
    ((MISSING_COUNT++))
  fi
done

if [ $MISSING_COUNT -eq 0 ]; then
  exit 0
else
  printf '%s\n' "${MISSING_YEARS[@]}"
  exit 1
fi
