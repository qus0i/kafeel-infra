#!/usr/bin/env bash
# Shared helpers for the scripts in this folder. Source it, don't run it.
set -euo pipefail

INFRA_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_COMPOSE="$INFRA_DIR/compose/app/compose.yml"

log() { printf '[%s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }
die() { log "ERROR: $*" >&2; exit 1; }

# require_env <staging|production>: validates the name and sets ENV_NAME/ENV_FILE/PROJECT.
require_env() {
  case "${1:-}" in
    staging | production) ENV_NAME="$1" ;;
    *) die "first argument must be 'staging' or 'production'" ;;
  esac
  ENV_FILE="$INFRA_DIR/compose/app/$ENV_NAME.env"
  PROJECT="kafeel-$ENV_NAME"
  [[ -f "$ENV_FILE" ]] || die "missing $ENV_FILE (copy it from $ENV_NAME.env.example)"
}

app_compose() {
  docker compose -p "$PROJECT" -f "$APP_COMPOSE" --env-file "$ENV_FILE" "$@"
}
