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
    python src/10_notify.py "${args[@]}" || error_echo "WARNING: failed to send notification email"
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

# run_step <script_path>
#
# Runs a .sh, .R, or .py script, streaming its stdout/stderr into the
# already-open log file. Exits the pipeline immediately on failure.
run_step() {
    local script="$1"
    local ext="${script##*.}"
    CURRENT_STEP="$script"

    print_header "Running script: $script"

    case "$ext" in
        sh)  bash "$script" ;;
        R)   Rscript "$script" ;;
        py)  python "$script" ;;
        *)   error_echo "ERROR: Unknown script extension '.$ext' for $script"; exit 1 ;;
    esac

    print_header "Completed script: $script" "-"
}

###############################################################
# PIPELINE STEPS
# Add or remove steps here as the project grows.
# The step name is just a human-readable label for the logs.
###############################################################

run_step "src/00_download_raw_data.sh"
run_step "src/01_interpolate_pop_raster.R"
run_step "src/02_process_pop_data.R"
run_step "src/03_calc_pop_centroids.R"
run_step "src/04_gen_best_track_data.R"
run_step "src/05_gen_wr_track_data.R"
run_step "src/06_precip_pipeline.sh"
run_step "src/07_gen_flood_data.py"

log "Pipeline complete. Data in $DATA_DIR/, log at $LOG_FILE"
