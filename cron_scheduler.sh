#!/usr/bin/env bash
# scripts/cron/run_gtropic_cron.sh
#
# Scheduled Sun 02:00 ET (NOAA/NCEI's timeline: Sun/Tue/Thu)
# IBTrACS updates land, so each run picks up the latest storm data.
#
# Crontab entry:
#   TZ=America/New_York
#   0 2 * * 7 "$HOME/gtropic_backend/cron_scheduler.sh" 2>&1 | while IFS= read -r line; do echo "$(date '+\%Y-\%m-\%d \%H:\%M:\%S') $line"; done  >> "$HOME/gtropic_backend/logs/cron_log.txt"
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
    -e "IMAGE_TAG=${IMAGE_TAG}" \
    -v "$SECRETS_DIR:/run/secrets:ro" \
    -v "$REPO_DIR/data:/project/data" \
    -v "$REPO_DIR/logs:/project/logs" \
    "gtropic:${IMAGE_TAG}"
