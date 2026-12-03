#!/usr/bin/env bash
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "$REPO_ROOT" || exit
export PYTHONPATH="${REPO_ROOT}/src${PYTHONPATH:+:${PYTHONPATH}}"

LOGGING_CONFIG="${REPO_ROOT}/logging_config.json"
INFO_LEVEL_EMOJI=$(jq -r '.level_emojis.info' "$LOGGING_CONFIG")
ERROR_LEVEL_EMOJI=$(jq -r '.level_emojis.error' "$LOGGING_CONFIG")
TIME_FORMAT=$(jq -r '.time_format' "$LOGGING_CONFIG")
TZ=$(jq -r '.time_zone' "$LOGGING_CONFIG")
export TZ

if [[ -z "${PYTHON_BIN:-}" ]]; then
  if command -v python > /dev/null 2>&1; then
    PYTHON_BIN=python
  elif command -v python3 > /dev/null 2>&1; then
    PYTHON_BIN=python3
  else
    PYTHON_BIN=python
  fi
fi

SCRIPT_DOWNLOAD_MISSING="${SCRIPT_DIR}/helpers/precip/b_download_missing_precip.sh"
SCRIPT_GEN_PARQUET="${SCRIPT_DIR}/helpers/precip/c_gen_precip_parquet.sh"
SCRIPT_CHECK_YEARS="${SCRIPT_DIR}/helpers/precip/a_check_missing_precip_years.sh"
SCRIPT_FINALIZE_PRECIP="${SCRIPT_DIR}/helpers/precip/h_finalize_precip_data.py"
SCRIPT_DERIVE_MASK="${SCRIPT_DIR}/helpers/precip/i_derive_era5land_mask.R"
SCRIPT_CHECK_MASK="${SCRIPT_DIR}/helpers/precip/j_check_mask_integrity.py"
SCRIPT_ERA5_BACKUP="${SCRIPT_DIR}/helpers/precip/k_download_era5_backup.py"

SHAPEFILE="${REPO_ROOT}/data/raw/geoBoundariesCGAZ_ADM2.geojson"
RAW_PRECIP_DIR="${REPO_ROOT}/data/raw/era5_precip"
INTERMEDIATE_PRECIP_DIR="${REPO_ROOT}/data/intermediate/04_precip/f_extract_precip_by_adm2"
HOURLY_PRECIP_DIR="${REPO_ROOT}/data/intermediate/04_precip/g_hourly_precip_data_per_year"
FINAL_PRECIP_DIR="${REPO_ROOT}/data/final/04_precip"
TRACKER_FILE="${RAW_PRECIP_DIR}/latest_downloaded.txt"

log() {
  echo "$(date +"$TIME_FORMAT") $INFO_LEVEL_EMOJI [04] $*"
}

error_log() {
  echo "$(date +"$TIME_FORMAT") $ERROR_LEVEL_EMOJI [04] $*" >&2
}

print_header() {
  local text=" $1 "
  local char="${2:--}"
  local pad=$(( (80 - ${#text}) / 2 ))

  printf "%s $INFO_LEVEL_EMOJI [04]" "$(date +"$TIME_FORMAT")"
  printf '%*s' "$pad" '' | tr ' ' "$char"
  printf '%s' "$text"
  printf '%*s\n' $(( 80 - pad - ${#text} )) '' | tr ' ' "$char"
}

read_tracker_date() {
  [ ! -f "$TRACKER_FILE" ] && { printf ''; return 0; }

  local value
  value=$(tr -d '[:space:]' < "$TRACKER_FILE")
  [ -z "$value" ] && { printf ''; return 0; }

  if [[ ! $value =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
    error_log "ERROR: Invalid tracker date in $TRACKER_FILE: $value"
    return 1
  fi

  printf '%s' "$value"
}

date_year() {
  local value="$1"
  [ -z "$value" ] && { printf ''; return 0; }
  printf '%s' "${value:0:4}"
}

add_rebuild_year() {
  local year="$1"
  local existing

  if [ ${#YEARS_TO_REBUILD[@]} -eq 0 ]; then
    YEARS_TO_REBUILD+=("$year")
    return 0
  fi

  for existing in "${YEARS_TO_REBUILD[@]}"; do
    [ "$existing" = "$year" ] && return 0
  done

  YEARS_TO_REBUILD+=("$year")
}

year_has_csvs() {
  local year="$1"
  compgen -G "${INTERMEDIATE_PRECIP_DIR}/${year}/*.csv" > /dev/null
}

min_rebuild_year() {
  local min_year="${YEARS_TO_REBUILD[0]}"
  local year

  for year in "${YEARS_TO_REBUILD[@]}"; do
    [ "$year" -lt "$min_year" ] && min_year="$year"
  done

  printf '%s' "$min_year"
}

max_rebuild_year() {
  local max_year="${YEARS_TO_REBUILD[0]}"
  local year

  for year in "${YEARS_TO_REBUILD[@]}"; do
    [ "$year" -gt "$max_year" ] && max_year="$year"
  done

  printf '%s' "$max_year"
}

DRY_RUN=0
SKIP_FETCH=0
SKIP_PARQUET=0
SKIP_CLEANUP=0
REBUILD_MASK=0
NUM_WORKERS=1

while [[ $# -gt 0 ]]; do
  case $1 in
    --dry-run) DRY_RUN=1; shift ;;
    --skip-fetch) SKIP_FETCH=1; shift ;;
    --skip-parquet) SKIP_PARQUET=1; shift ;;
    --skip-cleanup) SKIP_CLEANUP=1; shift ;;
    --rebuild-mask) REBUILD_MASK=1; shift ;;
    --workers) NUM_WORKERS="$2"; shift 2 ;;
    *) exit 1 ;;
  esac
done

validate_prerequisites() {
  print_header "PRE-FLIGHT VALIDATION" "-"
  local errors=0

  for script in "$SCRIPT_DOWNLOAD_MISSING" "$SCRIPT_GEN_PARQUET" "$SCRIPT_CHECK_YEARS" "$SCRIPT_FINALIZE_PRECIP" \
    "$SCRIPT_DERIVE_MASK" "$SCRIPT_CHECK_MASK" "$SCRIPT_ERA5_BACKUP"; do
    [ -f "$script" ] || { error_log "ERROR: $script not found"; ((errors++)); }
  done

  [ -f "$SHAPEFILE" ] || { error_log "ERROR: Shapefile not found"; ((errors++)); }

  for dir in "$RAW_PRECIP_DIR" "$INTERMEDIATE_PRECIP_DIR" "$HOURLY_PRECIP_DIR" "$FINAL_PRECIP_DIR"; do
    [ -d "$dir" ] || mkdir -p "$dir"
    [ -w "$dir" ] || { error_log "ERROR: $dir not writable"; ((errors++)); }
  done

  if [ $errors -gt 0 ]; then
    error_log "Validation failed with $errors error(s)"
    exit 1
  fi
}

cleanup_year_inputs() {
  local year="$1"
  local current_year
  current_year=$(date +%Y)
  local parquet_file="${FINAL_PRECIP_DIR}/${year}.parquet"
  local raw_year_dir="${RAW_PRECIP_DIR}/${year}"
  local intermediate_year_dir="${INTERMEDIATE_PRECIP_DIR}/${year}"

  if [ "$year" -ge "$current_year" ]; then
    log "Skipping cleanup for $year because it is not finalized"
    return 0
  fi

  if [ ! -f "$parquet_file" ]; then
    error_log "ERROR: Refusing to clean $year inputs because $parquet_file is missing"
    return 1
  fi

  if [ ! -d "$raw_year_dir" ] && [ ! -d "$intermediate_year_dir" ]; then
    log "No daily precipitation inputs to clean for $year"
    return 0
  fi

  if [ $DRY_RUN -eq 1 ]; then
    [ -d "$raw_year_dir" ] && log "Would delete $raw_year_dir"
    [ -d "$intermediate_year_dir" ] && log "Would delete $intermediate_year_dir"
  else
    [ -d "$raw_year_dir" ] && rm -rf "$raw_year_dir"
    [ -d "$intermediate_year_dir" ] && rm -rf "$intermediate_year_dir"
    log "Deleted finalized daily precipitation inputs for $year"
  fi
}

# Derive the ERA5-Land mask, check it against the hourly parquets, then
# download the ERA5 backup for masked ADM2s. This runs after the ERA5-Land
# hourly parquets are ready.
# Optional $1: YYYY-YYYY range whose backup parquets must be rebuilt.
run_mask_check_and_backup() {
  print_header "ERA5-LAND MASK" "-"
  local mask_args=()
  [ $REBUILD_MASK -eq 1 ] && mask_args=(--rebuild)
  if ! Rscript "$SCRIPT_DERIVE_MASK" ${mask_args[@]+"${mask_args[@]}"}; then
    error_log "ERROR: ERA5-Land mask derivation failed"
    exit 1
  fi

  print_header "MASK INTEGRITY CHECK" "-"
  if ! "$PYTHON_BIN" "$SCRIPT_CHECK_MASK"; then
    error_log "ERROR: ERA5-Land mask disagrees with the hourly parquets (see data/intermediate/04_precip/era5land_mask/integrity_report.txt)"
    exit 1
  fi

  print_header "ERA5 BACKUP FOR MASKED ADM2s" "-"
  local years_arg=()
  [ -n "${1:-}" ] && years_arg=(--years "$1")
  if ! "$PYTHON_BIN" "$SCRIPT_ERA5_BACKUP" ${years_arg[@]+"${years_arg[@]}"}; then
    error_log "ERROR: ERA5 backup download failed"
    exit 1
  fi
}

validate_prerequisites

TRACKER_BEFORE=$(read_tracker_date) || exit 1

print_header "PHASE 1: CHECK MISSING YEARS" "-"

if bash "$SCRIPT_CHECK_YEARS"; then
  log "Final precipitation exposure parquets are up to date"
else
  log "Missing final precipitation exposure parquets detected; continuing update flow"
fi

if [ $SKIP_FETCH -eq 0 ]; then
  print_header "PHASE 2: FETCH AND EXTRACT" "-"

  if [ $DRY_RUN -eq 1 ]; then
    bash "$SCRIPT_DOWNLOAD_MISSING" --workers "$NUM_WORKERS" --dry-run
  else
    if ! bash "$SCRIPT_DOWNLOAD_MISSING" --workers "$NUM_WORKERS"; then
      error_log "ERROR: Phase 2 failed"
      exit 1
    fi
  fi
fi

TRACKER_AFTER=$(read_tracker_date) || exit 1

BACKUP_DONE=0

if [ $SKIP_PARQUET -eq 0 ]; then
  print_header "PHASE 3: GENERATE HOURLY PARQUET" "-"

  CURRENT_YEAR=$(date +%Y)
  PREVIOUS_YEAR=$((CURRENT_YEAR - 1))
  CURRENT_YEAR_PARQUET="${HOURLY_PRECIP_DIR}/${CURRENT_YEAR}.parquet"
  TRACKER_BEFORE_YEAR=$(date_year "$TRACKER_BEFORE")
  TRACKER_AFTER_YEAR=$(date_year "$TRACKER_AFTER")
  YEARS_TO_REBUILD=()
  YEARS_TO_CLEANUP=()

  if [ -z "$TRACKER_BEFORE" ]; then
    log "No precipitation download tracker found; rebuilding only $CURRENT_YEAR"
    add_rebuild_year "$CURRENT_YEAR"
  elif [ "$TRACKER_AFTER" != "$TRACKER_BEFORE" ]; then
    log "New precipitation downloads detected: $TRACKER_BEFORE -> $TRACKER_AFTER"
    add_rebuild_year "$CURRENT_YEAR"

    if [ "$TRACKER_BEFORE_YEAR" != "$CURRENT_YEAR" ] && [ "$TRACKER_AFTER_YEAR" = "$CURRENT_YEAR" ]; then
      log "Download tracker reached $CURRENT_YEAR; finalizing $PREVIOUS_YEAR before cleanup"
      add_rebuild_year "$PREVIOUS_YEAR"
      year_has_csvs "$PREVIOUS_YEAR" && YEARS_TO_CLEANUP+=("$PREVIOUS_YEAR")
    fi
  else
    log "No new precipitation downloads detected; skipping parquet regeneration"
  fi

  if [ ! -f "$CURRENT_YEAR_PARQUET" ] && year_has_csvs "$CURRENT_YEAR"; then
    log "Current-year CSVs found but hourly $CURRENT_YEAR.parquet is missing; regenerating"
    add_rebuild_year "$CURRENT_YEAR"
  fi

  if [ ${#YEARS_TO_REBUILD[@]} -gt 0 ]; then
    START_YEAR=$(min_rebuild_year)
    END_YEAR=$(max_rebuild_year)

    if [ $DRY_RUN -eq 1 ]; then
      log "Would regenerate hourly parquet for $START_YEAR through $END_YEAR"
    else
      if ! bash "$SCRIPT_GEN_PARQUET" --workers "$NUM_WORKERS" "$START_YEAR" "$END_YEAR"; then
        error_log "ERROR: Phase 3 failed. CSVs intact in data/intermediate/04_precip/f_extract_precip_by_adm2/"
        exit 1
      fi

      run_mask_check_and_backup "$START_YEAR-$END_YEAR"
      BACKUP_DONE=1

      print_header "PHASE 4: FINALIZE LOCAL DAILY PARQUET" "-"

      if ! "$PYTHON_BIN" "$SCRIPT_FINALIZE_PRECIP" --years "$START_YEAR-$END_YEAR" --overwrite; then
        error_log "ERROR: Phase 4 failed"
        exit 1
      fi

      if [ $SKIP_CLEANUP -eq 0 ] && [ ${#YEARS_TO_CLEANUP[@]} -gt 0 ]; then
        print_header "PHASE 5: CLEANUP FINALIZED DAILY FILES" "-"

        for year in "${YEARS_TO_CLEANUP[@]}"; do
          if ! cleanup_year_inputs "$year"; then
            error_log "ERROR: Cleanup failed for $year"
            exit 1
          fi
        done
      fi
    fi
  fi

  if [ $DRY_RUN -eq 1 ]; then
    log "Would finalize any missing local daily precipitation parquets"
  else
    [ $BACKUP_DONE -eq 0 ] && run_mask_check_and_backup

    print_header "FINALIZE MISSING LOCAL DAILY PARQUETS" "-"

    if ! "$PYTHON_BIN" "$SCRIPT_FINALIZE_PRECIP"; then
      error_log "ERROR: Missing-finalization phase failed"
      exit 1
    fi
  fi
fi

print_header "COMPLETED" "-"
exit 0
