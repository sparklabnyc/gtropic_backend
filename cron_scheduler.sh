#!/usr/bin/env bash
# scripts/cron/run_gtropic_cron.sh
#
# Scheduled Mon/Wed/Fri 06:00 ET, one day after NOAA/NCEI's Sun/Tue/Thu
# IBTrACS updates land, so each run picks up the latest storm data.
#
# Crontab entry:
#   TZ=America/New_York
#   0 6 * * 1,3,5 /bin/bash "$HOME/gtropic_backend/scripts/cron/run_gtropic_cron.sh" >> "$HOME/gtropic_backend/logs/cron_wrapper.log" 2>&1
set -euo pipefail

# cron only provides PATH=/usr/bin:/bin, so add Docker's locations
export PATH="/usr/local/bin:$HOME/.docker/bin:/Applications/Docker.app/Contents/Resources/bin:/usr/bin:/bin"

REPO_DIR="$HOME/gtropic_backend"
SECRETS_DIR="$HOME/.config/gtropic/secrets"

cd "$REPO_DIR"
git checkout main
git pull --ff-only origin main

IMAGE_TAG="$(git rev-parse --short HEAD)"
docker build --target prod -t "gtropic:${IMAGE_TAG}" .

docker run --dns=1.1.1.1 --dns=8.8.8.8 --rm \
    -v "$SECRETS_DIR:/run/secrets:ro" \
    -v "$REPO_DIR/data:/project/data" \
    -v "$REPO_DIR/logs:/project/logs" \
    "gtropic:${IMAGE_TAG}"
