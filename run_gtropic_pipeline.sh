#!/usr/bin/env bash
set -euo pipefail  # exit on error, unset vars, pipe failures
R -s -e "renv::snapshot(prompt = FALSE)"

###############################################################
# CONFIGURATION
###############################################################
DATA_DIR="./data"
LOG_DIR="./logs"
export TZ='America/New_York'

###############################################################
# LOGGING
###############################################################
log() { echo "$(date '+%Y-%m-%d %H:%M:%S') ℹ️ [MA] $*"; }
error_echo() { echo "$(date '+%Y-%m-%d %H:%M:%S') ❌ [MA] $*"; }

print_header() {
    local text=" $1 "
    local char="${2:-=}"
    local pad=$(( (80 - ${#text}) / 2 ))
    printf "%s ℹ️ [MA]" "$(date '+%Y-%m-%d %H:%M:%S')"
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
# All output from every step — plus [main] messages — goes here.
TIMESTAMP="$(date '+%m-%d-%Y_%H-%M-%S')"
LOG_FILE="$LOG_DIR/${TIMESTAMP}.txt"

# Redirect all stdout and stderr from this point forward into the log file,
# while also echoing to the terminal so progress is visible during a run.
exec > >(tee -a "$LOG_FILE") 2>&1

log "Pipeline started at $TIMESTAMP"
log "Logging to $LOG_FILE"
log "Data directory: $DATA_DIR"

###############################################################
# STEP RUNNER
###############################################################

# run_step <step_name> <script_path>
#
# Runs a .sh, .R, or .py script, streaming its stdout/stderr into the
# already-open log file. Exits the pipeline immediately on failure.
run_step() {
    local script="$1"
    local ext="${script##*.}"

    print_header "Running script: $script"

    case "$ext" in
        sh)  bash "$script" ;;
        R)   Rscript "$script" ;;
        py)  python3 "$script" ;;
        *)   error_echo "ERROR: Unknown script extension '.$ext' for $script"; exit 1 ;;
    esac

    print_header "Completed script: $script"
}

###############################################################
# PIPELINE STEPS
# Add or remove steps here as the project grows.
# The step name is just a human-readable label for the logs.
###############################################################

run_step "src/00_download_raw_data.sh"
run_step "src/01_interpolate_pop_raster.R"
run_step "src/03_calc_pop_centroids.R"
run_step "src/04_gen_best_track_data.R"

log "Pipeline complete. Data in $DATA_DIR/, log at $LOG_FILE"
