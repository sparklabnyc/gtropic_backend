#!/usr/bin/env bash
# =============================================================================
# Process wind data needed for G-TROPIC
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "$REPO_ROOT"
export PYTHONPATH="${REPO_ROOT}/src${PYTHONPATH:+:${PYTHONPATH}}"

LOGGING_CONFIG="logging_config.json"
INFO_LEVEL_EMOJI=$(jq -r '.level_emojis.info' "$LOGGING_CONFIG")
ERROR_LEVEL_EMOJI=$(jq -r '.level_emojis.error' "$LOGGING_CONFIG")
TIME_FORMAT=$(jq -r '.time_format' "$LOGGING_CONFIG")
TZ=$(jq -r '.time_zone' "$LOGGING_CONFIG")
export TZ

HELPER_DIR="${SCRIPT_DIR}/helpers/wind"

if [[ -z "${PYTHON_BIN:-}" ]]; then
    if command -v python > /dev/null 2>&1; then
        PYTHON_BIN=python
    elif command -v python3 > /dev/null 2>&1; then
        PYTHON_BIN=python3
    else
        PYTHON_BIN=python
    fi
fi

log() { echo "$(date +"$TIME_FORMAT") $INFO_LEVEL_EMOJI [02] $*"; }
error_log() { echo "$(date +"$TIME_FORMAT") $ERROR_LEVEL_EMOJI [02] $*" >&2; }

print_header() {
    local text=" $1 "
    local char="${2:--}"
    local pad=$(( (80 - ${#text}) / 2 ))
    printf "%s $INFO_LEVEL_EMOJI [02]" "$(date +"$TIME_FORMAT")"
    printf '%*s' "$pad" '' | tr ' ' "$char"
    printf '%s' "$text"
    printf '%*s\n' $(( 80 - pad - ${#text} )) '' | tr ' ' "$char"
}

run_step() {
    local script="$1"
    local ext="${script##*.}"

    print_header "Running script: ${script#"$REPO_ROOT"/}"

    case "$ext" in
        sh) bash "$script" ;;
        R) Rscript "$script" ;;
        py) "$PYTHON_BIN" "$script" ;;
        *) error_log "ERROR: Unknown script extension '.$ext' for $script"; exit 1 ;;
    esac

    print_header "Completed script: ${script#"$REPO_ROOT"/}" "-"
}

if [[ ! -d "$HELPER_DIR" ]]; then
    error_log "ERROR: Helper directory not found: $HELPER_DIR"
    exit 1
fi

print_header "Beginning G-TROPIC Wind Data Processing" "-"

shopt -s nullglob
helper_scripts=("$HELPER_DIR"/*)
shopt -u nullglob

if [[ ${#helper_scripts[@]} -eq 0 ]]; then
    error_log "ERROR: No helper scripts found in $HELPER_DIR"
    exit 1
fi

for script in "${helper_scripts[@]}"; do
    [[ -f "$script" ]] || continue
    run_step "$script"
done

print_header "Wind data processing complete" "-"
