#!/usr/bin/env bash
set -euo pipefail  # exit on error, unset vars, pipe failures
R -s -e "renv::snapshot(prompt = FALSE)"

###############################################################
# CONFIGURATION
###############################################################
DATA_DIR="./data"
LOG_DIR="./logs"
ASCII_ART_FILE="./assets/symbol_ascii.txt"
INTERACTIVE=0
if [[ -t 1 ]]; then
    INTERACTIVE=1
fi

# Read in logging config
LOGGING_CONFIG="logging_config.json"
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

###############################################################
# LOGGING
###############################################################
log() { echo "$(date +"$TIME_FORMAT") $INFO_LEVEL_EMOJI [MA] $*"; }
error_echo() { echo "$(date +"$TIME_FORMAT") $ERROR_LEVEL_EMOJI [MA] $*"; }

print_header() {
    local text=" $1 "
    local char="${2:-=}"
    local pad=$(( (80 - ${#text}) / 2 ))
    printf "%s $INFO_LEVEL_EMOJI [MA]" "$(date +"$TIME_FORMAT")"
    printf '%*s' "$pad" '' | tr ' ' "$char"
    printf '%s' "$text"
    printf '%*s\n' $(( 80 - pad - ${#text} )) '' | tr ' ' "$char"
}

###############################################################
# SETUP
###############################################################

# Create required directories if they don't exist.
mkdir -p "$DATA_DIR" "$LOG_DIR"

# Open a single timestamped log file for this entire run.
# All output from every step, plus [MA] messages, goes here.
TIMESTAMP="$(date '+%m-%d-%Y_%H-%M-%S')"
LOG_FILE="$LOG_DIR/${TIMESTAMP}.txt"

# Redirect all stdout and stderr from this point forward into the log file,
# while also echoing to the terminal so progress is visible during a run.
exec > >(tee -a "$LOG_FILE") 2>&1

if [[ $INTERACTIVE -eq 1 ]]; then
    cat "$ASCII_ART_FILE"
else
    cat "$ASCII_ART_FILE" >> "$LOG_FILE"
fi

log "Pipeline started at $TIMESTAMP"
log "Logging to $LOG_FILE"
log "Container image tag: ${IMAGE_TAG:-not provided}"
log "Data directory: $DATA_DIR"

###############################################################
# EMAIL NOTIFICATIONS
###############################################################

CURRENT_STEP=""

# notify <success|failure>
#
# Emails maintainers with the run's outcome. Never allowed to fail the
# pipeline itself: a broken notification shouldn't mask the real exit code.
notify() {
    local status="$1"
    local args=(--status "$status" --log-file "$LOG_FILE")
    if [ "$status" = "failure" ] && [ -n "$CURRENT_STEP" ]; then
        args+=(--error-step "$CURRENT_STEP")
    fi
    python src/08_notify.py "${args[@]}" || error_echo "WARNING: failed to send notification email"
}

on_exit() {
    local exit_code=$?
    if [ "$exit_code" -eq 0 ]; then
        notify success
    else
        error_echo "Pipeline failed during: ${CURRENT_STEP:-unknown step} (exit code $exit_code)"
        notify failure
    fi
    exit "$exit_code"
}
trap on_exit EXIT

###############################################################
# STEP RUNNER
###############################################################

# run_step <script_path> [script_arg ...]
#
# Runs a .sh, .R, or .py script, streaming its stdout/stderr into the
# already-open log file. Any arguments after the script path are passed to the
# script unchanged. Exits the pipeline immediately on failure.
run_step() {
    local script="$1"
    shift
    local args=("$@")
    local ext="${script##*.}"
    local command
    printf -v command '%q ' "$script" "${args[@]}"
    command="${command% }"
    CURRENT_STEP="$command"

    print_header "Running script: $command"

    case "$ext" in
        sh)  bash "$script" "${args[@]}" ;;
        R)   Rscript "$script" "${args[@]}" ;;
        py)  "$PYTHON_BIN" "$script" "${args[@]}" ;;
        *)   error_echo "ERROR: Unknown script extension '.$ext' for $command"; exit 1 ;;
    esac

    print_header "Completed script: $command" "-"
}

###############################################################
# PIPELINE STEPS
# Add or remove steps here as the project grows.
# The step name is just a human-readable label for the logs.
###############################################################

run_step "src/00_download_raw_data.sh"
run_step "src/01_process_pop_adm2_data.sh"
run_step "src/02_process_wind_data.sh" --regenerate-wind
run_step "src/03_process_flood_data.py"
run_step "src/04_process_precip_data.sh"
run_step "src/05_validate_dataset.py"
run_step "src/06_write_codebook.py"
run_step "src/07_publish_to_hdv.py" --update-historical

log "Pipeline complete. Data in $DATA_DIR/, log at $LOG_FILE"
