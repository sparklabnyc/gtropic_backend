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

CURRENT_YEAR=$(date +%Y)
PREVIOUS_YEAR=$((CURRENT_YEAR - 1))
LOOKBACK_DAYS=6
CUTOFF_DATE=$(date -v-${LOOKBACK_DAYS}d +%Y-%m-%d)

is_leap_year() {
  local year=$1
  ((year % 4 == 0 && year % 100 != 0)) || ((year % 400 == 0))
}

get_days_in_year() {
  if is_leap_year "$1"; then echo 366; else echo 365; fi
}

get_day_of_year() {
  date -j -f "%Y-%m-%d" "$1" +"%j"
}

PREV_YEAR_MISSING=()
if [ ! -f "${FINAL_PRECIP_DIR}/${PREVIOUS_YEAR}.parquet" ]; then
  EXPECTED_DAYS=$(get_days_in_year $PREVIOUS_YEAR)
  PREV_YEAR_DIR="${PRECIP_CSV_DIR}/${PREVIOUS_YEAR}"

  for day_of_year in $(seq 1 "$EXPECTED_DAYS"); do
    date_check=$(date -j -f "%Y-%m-%d" -v+$((day_of_year - 1))d "${PREVIOUS_YEAR}-01-01" +"%Y-%m-%d")
    csv_file="${PREV_YEAR_DIR}/precip_$(echo "$date_check" | tr '-' '_').csv"
    [ ! -f "$csv_file" ] && PREV_YEAR_MISSING+=("$date_check")
  done
fi

CURR_YEAR_MISSING=()
CURR_YEAR_DIR="${PRECIP_CSV_DIR}/${CURRENT_YEAR}"
mkdir -p "$CURR_YEAR_DIR"
CUTOFF_DAY_OF_YEAR=$(get_day_of_year "$CUTOFF_DATE")

for day_of_year in $(seq 1 "$CUTOFF_DAY_OF_YEAR"); do
  date_check=$(date -j -f "%Y-%m-%d" -v+$((day_of_year - 1))d "${CURRENT_YEAR}-01-01" +"%Y-%m-%d")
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
