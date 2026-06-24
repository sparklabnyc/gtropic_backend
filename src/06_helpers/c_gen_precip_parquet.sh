#!/usr/bin/env bash
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
cd "$REPO_ROOT" || exit

LOGGING_CONFIG="logging_config.json"
INFO_LEVEL_EMOJI=$(jq -r '.level_emojis.info' "$LOGGING_CONFIG")
ERROR_LEVEL_EMOJI=$(jq -r '.level_emojis.error' "$LOGGING_CONFIG")
TIME_FORMAT=$(jq -r '.time_format' "$LOGGING_CONFIG")
TZ=$(jq -r '.time_zone' "$LOGGING_CONFIG")
export TZ

SCRIPT_GEN_EXPOSURE="${SCRIPT_DIR}/g_gen_precip_exposure_data.R"

log() { echo "$(date +"$TIME_FORMAT") $INFO_LEVEL_EMOJI [6c] $*"; }
error_log() { echo "$(date +"$TIME_FORMAT") $ERROR_LEVEL_EMOJI [6c] $*" >&2; }

NUM_WORKERS=1
START_YEAR=""
END_YEAR=""

while [[ $# -gt 0 ]]; do
  case $1 in
    --workers)
      NUM_WORKERS="$2"
      shift 2
      ;;
    *)
      if [ -z "$START_YEAR" ]; then
        START_YEAR="$1"
      elif [ -z "$END_YEAR" ]; then
        END_YEAR="$1"
      else
        exit 1
      fi
      shift
      ;;
  esac
done

[ -z "$START_YEAR" ] && { error_log "Error: START_YEAR required"; exit 1; }
[ -z "$END_YEAR" ] && END_YEAR="$START_YEAR"

[[ $START_YEAR =~ ^[0-9]{4}$ ]] || { error_log "Error: Invalid year format"; exit 1; }
[[ $END_YEAR =~ ^[0-9]{4}$ ]] || { error_log "Error: Invalid year format"; exit 1; }
[ "$START_YEAR" -le "$END_YEAR" ] || { error_log "Error: START_YEAR must be <= END_YEAR"; exit 1; }
[ -f "$SCRIPT_GEN_EXPOSURE" ] || { error_log "Error: g_gen_precip_exposure_data.R not found"; exit 1; }

log "Generating precipitation parquet(s) for $START_YEAR through $END_YEAR"
Rscript "$SCRIPT_GEN_EXPOSURE" \
  --start_year "$START_YEAR" \
  --end_year "$END_YEAR" \
  --num_workers "$NUM_WORKERS"

exit $?
