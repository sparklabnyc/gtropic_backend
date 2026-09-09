#!/usr/bin/env bash
set -euo pipefail

SECRETS_DIR="${GTROPIC_SECRETS_DIR:-/run/secrets}"
ROOT_DIR="/project"
RUN_PIPELINE=1

usage() {
  cat >&2 <<'EOF'
Usage: docker run <image> [--no-run] [command ...]

  --no-run   Stage secrets, then drop into bash instead of running the pipeline.
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --no-run)
      RUN_PIPELINE=0
      shift
      ;;
    --)
      shift
      break
      ;;
    *)
      if [ "$1" = "-h" ] || [ "$1" = "--help" ]; then
        usage
        exit 0
      fi
      break
      ;;
  esac
done

copy_secret() {
  local src="$1"
  local dst="$2"

  if [ ! -f "$src" ]; then
    echo "Missing required secret: $src" >&2
    exit 1
  fi

  install -m 600 "$src" "$dst"
}

copy_secret "$SECRETS_DIR/.cdsapirc" /root/.cdsapirc

copy_secret "$SECRETS_DIR/dataverse_config.json" "$ROOT_DIR/dataverse_config.json"

copy_secret "$SECRETS_DIR/smtp_config.json" "$ROOT_DIR/smtp_config.json"

if [ $# -gt 0 ]; then
  exec "$@"
fi

if [ "$RUN_PIPELINE" -eq 0 ]; then
  exec bash
fi

exec bash "$ROOT_DIR/run_gtropic_pipeline.sh"
