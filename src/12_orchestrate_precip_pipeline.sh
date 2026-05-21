#!/bin/bash
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
LOG_DIR="${PROJECT_ROOT}/logs"
mkdir -p "$LOG_DIR"

TIMESTAMP=$(date '+%Y-%m-%d_%H-%M-%S')
LOG_FILE="${LOG_DIR}/precip_pipeline_${TIMESTAMP}.log"

SCRIPT_11="${SCRIPT_DIR}/11_download_missing_precip.sh"
SCRIPT_10="${SCRIPT_DIR}/10_gen_precip_parquet.sh"
SCRIPT_CHECK_YEARS="${SCRIPT_DIR}/08_check_missing_precip_years.sh"

SHAPEFILE="${PROJECT_ROOT}/data/shapefiles/geoBoundariesCGAZ_ADM2.geojson"
RAW_PRECIP_DIR="${PROJECT_ROOT}/data/raw/era5_precip"
PROCESSED_PRECIP_DIR="${PROJECT_ROOT}/data/processed/precip"

log() {
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" | tee -a "$LOG_FILE"
}

log_section() {
  echo "" | tee -a "$LOG_FILE"
  echo "== $1 ==" | tee -a "$LOG_FILE"
  echo "" | tee -a "$LOG_FILE"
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

  for script in "$SCRIPT_11" "$SCRIPT_10" "$SCRIPT_CHECK_YEARS"; do
    [ -f "$script" ] || { log "ERROR: $script not found"; ((errors++)); }
  done

  [ -f "$SHAPEFILE" ] || { log "ERROR: Shapefile not found"; ((errors++)); }

  for dir in "$RAW_PRECIP_DIR" "$PROCESSED_PRECIP_DIR"; do
    [ -d "$dir" ] || mkdir -p "$dir"
    [ -w "$dir" ] || { log "ERROR: $dir not writable"; ((errors++)); }
  done

  if [ $errors -gt 0 ]; then
    log "Validation failed with $errors error(s)"
    exit 1
  fi
}

cleanup_old_netcdfs() {
  log_section "PHASE 4: CLEANUP OLD NETCDF FILES"
  [ ! -d "$RAW_PRECIP_DIR" ] && { log "No raw data to clean"; return 0; }

  local cutoff=$(date -v-31d '+%Y-%m-%d')
  local old_files=$(find "$RAW_PRECIP_DIR" -name "*.nc" -type f -newermt "$cutoff" -prune -o -type f -print 2>/dev/null | wc -l)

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

bash "$SCRIPT_CHECK_YEARS" 2>&1 | tee -a "$LOG_FILE"

if [ $SKIP_FETCH -eq 0 ]; then
  log_section "PHASE 2: FETCH AND EXTRACT"

  if [ $DRY_RUN -eq 1 ]; then
    bash "$SCRIPT_11" --workers "$NUM_WORKERS" --dry-run 2>&1 | tee -a "$LOG_FILE"
  else
    bash "$SCRIPT_11" --workers "$NUM_WORKERS" 2>&1 | tee -a "$LOG_FILE"
    if [ $? -ne 0 ]; then
      log "ERROR: Phase 2 failed"
      exit 1
    fi
  fi
fi

if [ $SKIP_PARQUET -eq 0 ]; then
  log_section "PHASE 3: GENERATE PARQUET"

  CURRENT_YEAR=$(date +%Y)
  LAST_COMPLETE_YEAR=$((CURRENT_YEAR - 1))
  PARQUET_FILE="${PROCESSED_PRECIP_DIR}/${LAST_COMPLETE_YEAR}/precip_${LAST_COMPLETE_YEAR}.parquet"

  if [ ! -f "$PARQUET_FILE" ]; then
    if [ $DRY_RUN -eq 1 ]; then
      log "Would generate parquet for $LAST_COMPLETE_YEAR"
    else
      bash "$SCRIPT_10" --workers "$NUM_WORKERS" "$LAST_COMPLETE_YEAR" 2>&1 | tee -a "$LOG_FILE"
      if [ $? -ne 0 ]; then
        log "ERROR: Phase 3 failed. CSVs intact in data/processed/precip/"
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
