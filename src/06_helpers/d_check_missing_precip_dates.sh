#!/usr/bin/env bash
set -u

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_ROOT" || exit

LOGGING_CONFIG="logging_config.json"
INFO_LEVEL_EMOJI=$(jq -r '.level_emojis.info' "$LOGGING_CONFIG")
TIME_FORMAT=$(jq -r '.time_format' "$LOGGING_CONFIG")
TZ=$(jq -r '.time_zone' "$LOGGING_CONFIG")
export TZ

PRECIP_CSV_DIR="${REPO_ROOT}/data/intermediate/06_precip"
FINAL_PRECIP_DIR="${REPO_ROOT}/data/final/precip"

log() { echo "$(date +"$TIME_FORMAT") $INFO_LEVEL_EMOJI [6d] $*" >&2; }

LOOKBACK_DAYS=6

calc_date() {
  python3 - "$@" <<'PY'
import sys
from datetime import date, timedelta

mode = sys.argv[1]
if mode == "today_minus_days":
    days = int(sys.argv[2])
    print((date.today() - timedelta(days=days)).isoformat())
elif mode == "add_days_from_ymd":
    year, month, day, days = map(int, sys.argv[2:6])
    print((date(year, month, day) + timedelta(days=days)).isoformat())
else:
    raise SystemExit(2)
PY
}

CURRENT_YEAR=$(date +%Y)
PREVIOUS_YEAR=$((CURRENT_YEAR - 1))
CUTOFF_DATE=$(calc_date today_minus_days "$LOOKBACK_DAYS") || exit 2

is_leap_year() {
  local year=$1
  ((year % 4 == 0 && year % 100 != 0)) || ((year % 400 == 0))
}

get_days_in_year() {
  if is_leap_year "$1"; then echo 366; else echo 365; fi
}

get_day_of_year() {
  python3 - "$1" <<'PY'
import sys
from datetime import datetime

try:
    print(datetime.strptime(sys.argv[1], "%Y-%m-%d").strftime("%j"))
except ValueError:
    raise SystemExit(2)
PY
}

PREV_YEAR_MISSING=()
if [ ! -f "${FINAL_PRECIP_DIR}/${PREVIOUS_YEAR}.parquet" ]; then
  EXPECTED_DAYS=$(get_days_in_year $PREVIOUS_YEAR)
  PREV_YEAR_DIR="${PRECIP_CSV_DIR}/${PREVIOUS_YEAR}"

  for day_of_year in $(seq 1 "$EXPECTED_DAYS"); do
    date_check=$(calc_date add_days_from_ymd "$PREVIOUS_YEAR" 1 1 $((day_of_year - 1))) || exit 2
    csv_file="${PREV_YEAR_DIR}/precip_$(echo "$date_check" | tr '-' '_').csv"
    [ ! -f "$csv_file" ] && PREV_YEAR_MISSING+=("$date_check")
  done
fi

CURR_YEAR_MISSING=()
CURR_YEAR_DIR="${PRECIP_CSV_DIR}/${CURRENT_YEAR}"
mkdir -p "$CURR_YEAR_DIR"
CUTOFF_DAY_OF_YEAR=$(get_day_of_year "$CUTOFF_DATE")

for day_of_year in $(seq 1 "$CUTOFF_DAY_OF_YEAR"); do
  date_check=$(calc_date add_days_from_ymd "$CURRENT_YEAR" 1 1 $((day_of_year - 1))) || exit 2
  [ "$date_check" \> "$CUTOFF_DATE" ] && break

  csv_file="${CURR_YEAR_DIR}/precip_$(echo "$date_check" | tr '-' '_').csv"
  [ ! -f "$csv_file" ] && CURR_YEAR_MISSING+=("$date_check")
done

TOTAL_MISSING=$((${#PREV_YEAR_MISSING[@]} + ${#CURR_YEAR_MISSING[@]}))

if [ $TOTAL_MISSING -eq 0 ]; then
  log "No missing precipitation dates found"
  exit 0
fi

log "Missing $TOTAL_MISSING precipitation date(s)"
[ ${#PREV_YEAR_MISSING[@]} -gt 0 ] && printf '%s\n' "${PREV_YEAR_MISSING[@]}"
[ ${#CURR_YEAR_MISSING[@]} -gt 0 ] && printf '%s\n' "${CURR_YEAR_MISSING[@]}"

exit 1
