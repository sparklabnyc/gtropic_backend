#!/usr/bin/env bash
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "$REPO_ROOT" || exit

LOGGING_CONFIG="logging_config.json"
INFO_LEVEL_EMOJI=$(jq -r '.level_emojis.info' "$LOGGING_CONFIG")
ERROR_LEVEL_EMOJI=$(jq -r '.level_emojis.error' "$LOGGING_CONFIG")
TIME_FORMAT=$(jq -r '.time_format' "$LOGGING_CONFIG")
TZ=$(jq -r '.time_zone' "$LOGGING_CONFIG")
export TZ

SCRIPT_DOWNLOAD_MISSING="${SCRIPT_DIR}/06_helpers/b_download_missing_precip.sh"
SCRIPT_GEN_PARQUET="${SCRIPT_DIR}/06_helpers/c_gen_precip_parquet.sh"
SCRIPT_CHECK_YEARS="${SCRIPT_DIR}/06_helpers/a_check_missing_precip_years.sh"

SHAPEFILE="${REPO_ROOT}/data/raw/geoBoundariesCGAZ_ADM2.geojson"
RAW_PRECIP_DIR="${REPO_ROOT}/data/raw/era5_precip"
INTERMEDIATE_PRECIP_DIR="${REPO_ROOT}/data/intermediate/06_precip"
FINAL_PRECIP_DIR="${REPO_ROOT}/data/final/precip"

log() {
  echo "$(date +"$TIME_FORMAT") $INFO_LEVEL_EMOJI [06] $*"
}

error_log() {
  echo "$(date +"$TIME_FORMAT") $ERROR_LEVEL_EMOJI [06] $*" >&2
}

log_section() {
  echo ""
  log "== $1 =="
  echo ""
}

calc_date() {
  python3 - "$@" <<'PY'
import sys
from datetime import date, timedelta

mode = sys.argv[1]
if mode == "today_minus_days":
    days = int(sys.argv[2])
    print((date.today() - timedelta(days=days)).isoformat())
else:
    raise SystemExit(2)
PY
}

DRY_RUN=0
SKIP_FETCH=0
SKIP_PARQUET=0
SKIP_CLEANUP=0
NUM_WORKERS=1

while [[ $# -gt 0 ]]; do
  case $1 in
    --dry-run) DRY_RUN=1; shift ;;
    --skip-fetch) SKIP_FETCH=1; shift ;;
    --skip-parquet) SKIP_PARQUET=1; shift ;;
    --skip-cleanup) SKIP_CLEANUP=1; shift ;;
    --workers) NUM_WORKERS="$2"; shift 2 ;;
    *) exit 1 ;;
  esac
done

validate_prerequisites() {
  log_section "PRE-FLIGHT VALIDATION"
  local errors=0

  for script in "$SCRIPT_DOWNLOAD_MISSING" "$SCRIPT_GEN_PARQUET" "$SCRIPT_CHECK_YEARS"; do
    [ -f "$script" ] || { error_log "ERROR: $script not found"; ((errors++)); }
  done

  [ -f "$SHAPEFILE" ] || { error_log "ERROR: Shapefile not found"; ((errors++)); }

  for dir in "$RAW_PRECIP_DIR" "$INTERMEDIATE_PRECIP_DIR" "$FINAL_PRECIP_DIR"; do
    [ -d "$dir" ] || mkdir -p "$dir"
    [ -w "$dir" ] || { error_log "ERROR: $dir not writable"; ((errors++)); }
  done

  if [ $errors -gt 0 ]; then
    error_log "Validation failed with $errors error(s)"
    exit 1
  fi
}

cleanup_old_netcdfs() {
  log_section "PHASE 4: CLEANUP OLD NETCDF FILES"
  [ ! -d "$RAW_PRECIP_DIR" ] && { log "No raw data to clean"; return 0; }

  local cutoff
  cutoff=$(calc_date today_minus_days 31) || { error_log "ERROR: Could not compute cleanup cutoff"; return 1; }
  local old_files
  old_files=$(find "$RAW_PRECIP_DIR" -name "*.nc" -type f -newermt "$cutoff" -prune -o -type f -print 2>/dev/null | wc -l)

  [ "$old_files" -eq 0 ] && { log "No old files to clean"; return 0; }

  if [ $DRY_RUN -eq 1 ]; then
    log "Would delete $old_files old NetCDF files"
  else
    find "$RAW_PRECIP_DIR" -name "*.nc" -type f -newermt "$cutoff" -prune -o -type f -delete 2>/dev/null
    log "Deleted $old_files old NetCDF files"
  fi
}

validate_prerequisites

log_section "PHASE 1: CHECK MISSING YEARS"

if bash "$SCRIPT_CHECK_YEARS"; then
  log "Annual precipitation parquets are up to date"
else
  log "Missing annual precipitation parquets detected; continuing update flow"
fi

if [ $SKIP_FETCH -eq 0 ]; then
  log_section "PHASE 2: FETCH AND EXTRACT"

  if [ $DRY_RUN -eq 1 ]; then
    bash "$SCRIPT_DOWNLOAD_MISSING" --workers "$NUM_WORKERS" --dry-run
  else
    if ! bash "$SCRIPT_DOWNLOAD_MISSING" --workers "$NUM_WORKERS"; then
      error_log "ERROR: Phase 2 failed"
      exit 1
    fi
  fi
fi

if [ $SKIP_PARQUET -eq 0 ]; then
  log_section "PHASE 3: GENERATE PARQUET"

  CURRENT_YEAR=$(date +%Y)
  LAST_COMPLETE_YEAR=$((CURRENT_YEAR - 1))
  PARQUET_FILE="${FINAL_PRECIP_DIR}/${LAST_COMPLETE_YEAR}.parquet"

  if [ ! -f "$PARQUET_FILE" ]; then
    if [ $DRY_RUN -eq 1 ]; then
      log "Would generate parquet for $LAST_COMPLETE_YEAR"
    else
      if ! bash "$SCRIPT_GEN_PARQUET" --workers "$NUM_WORKERS" "$LAST_COMPLETE_YEAR"; then
        error_log "ERROR: Phase 3 failed. CSVs intact in data/intermediate/06_precip/"
        exit 1
      fi
    fi
  fi
fi

if [ $SKIP_CLEANUP -eq 0 ]; then
  cleanup_old_netcdfs
fi

log_section "COMPLETED"
exit 0
