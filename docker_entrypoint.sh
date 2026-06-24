#!/usr/bin/env bash
set -euo pipefail

SECRETS_DIR="${GTROPIC_SECRETS_DIR:-/run/secrets}"
ROOT_DIR="/project"

copy_secret() {
  local src="$1"
  local dst="$2"

  if [ ! -f "$src" ]; then
    echo "Missing required secret: $src" >&2
    exit 1
  fi

  install -m 600 "$src" "$dst"
}

if [ -f "$SECRETS_DIR/.cdsapirc" ]; then
  install -d -m 700 /root
  copy_secret "$SECRETS_DIR/.cdsapirc" /root/.cdsapirc
fi

copy_secret "$SECRETS_DIR/dataverse_config.json" "$ROOT_DIR/dataverse_config.json"

exec bash "$ROOT_DIR/run_gtropic_pipeline.sh"
