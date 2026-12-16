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

  # POSTGRES_PASSWORD is placed inside DATABASE_URL, so it must not need URL encoding.
  local pw
  pw="$(get_env_var "$ENV_FILE" POSTGRES_PASSWORD)"
  [[ "$pw" =~ ^[A-Za-z0-9._~-]+$ ]] \
    || die "POSTGRES_PASSWORD in $ENV_FILE must use only letters, digits and . _ ~ - (try: openssl rand -hex 32)"
}

app_compose() {
  docker compose -p "$PROJECT" -f "$APP_COMPOSE" --env-file "$ENV_FILE" "$@"
}

# get_env_var <file> <name>: prints the value of NAME=... in an env file (empty if
# absent). Like Compose, a value wrapped in matching single or double quotes is
# read without them.
get_env_var() {
  local v
  v="$(sed -n "s/^$2=//p" "$1" | tail -n 1)"
  if [[ ${#v} -ge 2 && ( "$v" == \'*\' || "$v" == \"*\" ) ]]; then
    v="${v:1:${#v}-2}"
  fi
  printf '%s\n' "$v"
}

# set_env_var <file> <name> <value>: replaces NAME=... in an env file, or appends it.
# The value is written as-is (no quoting), like the rest of the env files.
set_env_var() {
  local file="$1" name="$2" value="$3" tmp
  tmp="$(mktemp)"
  # Passed through ENVIRON, not -v, so backslashes (e.g. "\n" in a key) stay as they are.
  N="$name" V="$value" awk '
    BEGIN { n = ENVIRON["N"]; v = ENVIRON["V"]; done = 0 }
    index($0, n "=") == 1 { if (!done) print n "=" v; done = 1; next }
    { print }
    END { if (!done) print n "=" v }
  ' "$file" >"$tmp"
  cat "$tmp" >"$file" # keeps the file's owner and chmod 600
  rm -f "$tmp"
}

# load_backup_config: reads /etc/kafeel/backup.env. When the R2 keys are in it,
# the rclone remote "r2" is defined from them through environment variables, so
# no `rclone config` step and no separate rclone.conf with secrets is needed.
load_backup_config() {
  # shellcheck disable=SC1090,SC1091
  source "${BACKUP_CONFIG:-/etc/kafeel/backup.env}"
  if [[ -n "${R2_ACCOUNT_ID:-}" ]]; then
    : "${R2_ACCESS_KEY_ID:?set R2_ACCESS_KEY_ID in backup.env}" "${R2_SECRET_ACCESS_KEY:?set R2_SECRET_ACCESS_KEY in backup.env}"
    export RCLONE_CONFIG_R2_TYPE=s3
    export RCLONE_CONFIG_R2_PROVIDER=Cloudflare
    export RCLONE_CONFIG_R2_ACCESS_KEY_ID="$R2_ACCESS_KEY_ID"
    export RCLONE_CONFIG_R2_SECRET_ACCESS_KEY="$R2_SECRET_ACCESS_KEY"
    export RCLONE_CONFIG_R2_ENDPOINT="https://$R2_ACCOUNT_ID.r2.cloudflarestorage.com"
    # The token is limited to existing buckets, so never try to create one.
    export RCLONE_CONFIG_R2_NO_CHECK_BUCKET=true
    export RCLONE_CONFIG_R2_ACL=private
  fi
}

# report_ok <url>: tells an Uptime Kuma "push" monitor that a job finished.
# Empty URL = nothing to do. A failed ping never fails the job itself.
report_ok() {
  [[ -n "${1:-}" ]] || return 0
  curl -fsS -m 10 --retry 2 -o /dev/null "$1" || log "warning: could not reach the monitor"
}
