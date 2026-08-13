#!/usr/bin/env bash
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../../.." && pwd)"
cd "$REPO_ROOT" || exit

LOGGING_CONFIG="${REPO_ROOT}/logging_config.json"
INFO_LEVEL_EMOJI=$(jq -r '.level_emojis.info' "$LOGGING_CONFIG")
ERROR_LEVEL_EMOJI=$(jq -r '.level_emojis.error' "$LOGGING_CONFIG")
TIME_FORMAT=$(jq -r '.time_format' "$LOGGING_CONFIG")
TZ=$(jq -r '.time_zone' "$LOGGING_CONFIG")
export TZ

CHECK_SCRIPT="${SCRIPT_DIR}/d_check_missing_precip_dates.sh"
DOWNLOAD_SCRIPT="${SCRIPT_DIR}/e_download_precip_data.py"
EXTRACT_SCRIPT="${SCRIPT_DIR}/f_extract_precip_by_adm2.R"

log() { echo "$(date +"$TIME_FORMAT") $INFO_LEVEL_EMOJI [4b] $*"; }
error_log() { echo "$(date +"$TIME_FORMAT") $ERROR_LEVEL_EMOJI [4b] $*" >&2; }

DRY_RUN=0
NUM_WORKERS=1

while [[ $# -gt 0 ]]; do
  case $1 in
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    --workers)
      NUM_WORKERS="$2"
      shift 2
      ;;
    *)
      exit 1
      ;;
  esac
done

[ -f "$CHECK_SCRIPT" ] || { error_log "Error: d_check_missing_precip_dates.sh not found"; exit 1; }
[ -f "$DOWNLOAD_SCRIPT" ] || { error_log "Error: e_download_precip_data.py not found"; exit 1; }
[ -f "$EXTRACT_SCRIPT" ] || { error_log "Error: f_extract_precip_by_adm2.R not found"; exit 1; }

CHECK_OUTPUT=$(bash "$CHECK_SCRIPT" 2>&1)
CHECK_EXIT=$?

if [ $CHECK_EXIT -eq 0 ]; then
  log "No missing precipitation dates found"
  exit 0
fi

if [ $CHECK_EXIT -gt 1 ]; then
  error_log "Error: missing-date checker failed"
  printf '%s\n' "$CHECK_OUTPUT" >&2
  exit $CHECK_EXIT
fi

MISSING_DATES=$(echo "$CHECK_OUTPUT" | grep -E "^[0-9]{4}-[0-9]{2}-[0-9]{2}$" || true)
[ -z "$MISSING_DATES" ] && { error_log "Error: Could not extract missing dates"; exit 1; }

FIRST_DATE=$(echo "$MISSING_DATES" | head -1)
LAST_DATE=$(echo "$MISSING_DATES" | tail -1)

[[ $FIRST_DATE =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || { error_log "Error: Invalid date format"; exit 1; }
[[ $LAST_DATE =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || { error_log "Error: Invalid date format"; exit 1; }

if [ $DRY_RUN -eq 1 ]; then
  log "Would download: $FIRST_DATE to $LAST_DATE"
  log "Would extract with $NUM_WORKERS workers"
  exit 0
fi

log "Downloading precipitation from $FIRST_DATE to $LAST_DATE"
python "$DOWNLOAD_SCRIPT" "$FIRST_DATE" "$LAST_DATE" || exit 1

log "Extracting precipitation with $NUM_WORKERS worker(s)"
Rscript "$EXTRACT_SCRIPT" \
  --start_date "$FIRST_DATE" \
  --end_date "$LAST_DATE" \
  --num_workers "$NUM_WORKERS"

exit $?
