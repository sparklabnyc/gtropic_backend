#!/bin/bash
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_07="${SCRIPT_DIR}/07_gen_precip_exposure_data.R"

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

[ -z "$START_YEAR" ] && { echo "Error: START_YEAR required" >&2; exit 1; }
[ -z "$END_YEAR" ] && END_YEAR="$START_YEAR"

[[ $START_YEAR =~ ^[0-9]{4}$ ]] || { echo "Error: Invalid year format" >&2; exit 1; }
[[ $END_YEAR =~ ^[0-9]{4}$ ]] || { echo "Error: Invalid year format" >&2; exit 1; }
[ "$START_YEAR" -le "$END_YEAR" ] || { echo "Error: START_YEAR must be <= END_YEAR" >&2; exit 1; }
[ -f "$SCRIPT_07" ] || { echo "Error: Script 07 not found" >&2; exit 1; }

Rscript "$SCRIPT_07" \
  --start_year "$START_YEAR" \
  --end_year "$END_YEAR" \
  --num_workers "$NUM_WORKERS"

exit $?
