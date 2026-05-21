#!/bin/bash
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
CHECK_SCRIPT="${SCRIPT_DIR}/09_check_missing_precip_dates.sh"
DOWNLOAD_SCRIPT="${SCRIPT_DIR}/05_download_precip_data.py"
EXTRACT_SCRIPT="${SCRIPT_DIR}/06_extract_precip_by_adm2.R"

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

[ -f "$CHECK_SCRIPT" ] || { echo "Error: check_missing_precip_dates.sh not found" >&2; exit 1; }
[ -f "$DOWNLOAD_SCRIPT" ] || { echo "Error: 05_download_precip_data.py not found" >&2; exit 1; }
[ -f "$EXTRACT_SCRIPT" ] || { echo "Error: 06_extract_precip_by_adm2.R not found" >&2; exit 1; }

CHECK_OUTPUT=$($CHECK_SCRIPT 2>&1)
CHECK_EXIT=$?

if [ $CHECK_EXIT -eq 0 ]; then
  exit 0
fi

MISSING_DATES=$(echo "$CHECK_OUTPUT" | grep -E "^[0-9]{4}-[0-9]{2}-[0-9]{2}$" || true)
[ -z "$MISSING_DATES" ] && { echo "Error: Could not extract missing dates" >&2; exit 1; }

FIRST_DATE=$(echo "$MISSING_DATES" | head -1)
LAST_DATE=$(echo "$MISSING_DATES" | tail -1)

[[ $FIRST_DATE =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || { echo "Error: Invalid date format" >&2; exit 1; }
[[ $LAST_DATE =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || { echo "Error: Invalid date format" >&2; exit 1; }

if [ $DRY_RUN -eq 1 ]; then
  echo "Would download: $FIRST_DATE to $LAST_DATE"
  echo "Would extract with $NUM_WORKERS workers"
  exit 0
fi

python "$DOWNLOAD_SCRIPT" "$FIRST_DATE" "$LAST_DATE" || exit 1

Rscript "$EXTRACT_SCRIPT" \
  --start_date "$FIRST_DATE" \
  --end_date "$LAST_DATE" \
  --num_workers "$NUM_WORKERS"

exit $?
