#!/usr/bin/env bash
# Restore an encrypted backup into an environment's database.
#   scripts/restore-db.sh staging db-production-20270101T020000Z.sql.gz.age /path/to/age-key.txt
# Restoring production backups into staging is the monthly restore test.
# This DROPS and recreates the target database, then loads the backup.
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

require_env "${1:-}"
FILE="${2:-}"
KEY="${3:-}"
[[ -n "$FILE" && -f "$KEY" ]] || die "usage: restore-db.sh <env> <backup-name> <age-identity-file>"
# shellcheck disable=SC1090,SC1091
source "${BACKUP_CONFIG:-/etc/kafeel/backup.env}"
: "${BACKUP_REMOTE:?}"

src_env="$(sed -E 's/^db-(staging|production)-.*/\1/' <<<"$FILE")"

if [[ "$ENV_NAME" == "production" ]]; then
  read -r -p "Restore into PRODUCTION? Type 'production' to continue: " answer
  [[ "$answer" == "production" ]] || die "aborted"
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

log "downloading $FILE"
rclone copyto "$BACKUP_REMOTE/db/$src_env/$FILE" "$tmp/$FILE"

# Decrypt and decompress fully BEFORE touching the database, so a wrong key or
# a corrupt file fails here and leaves the current database untouched.
log "decrypting and checking the backup"
age -d -i "$KEY" "$tmp/$FILE" | gunzip >"$tmp/restore.sql"
grep -q "PostgreSQL database dump complete" "$tmp/restore.sql" \
  || die "backup looks incomplete (no end-of-dump marker); database left untouched"

log "stopping api"
app_compose stop api

log "recreating the $ENV_NAME database"
# shellcheck disable=SC2016 # expanded inside the container
app_compose exec -T postgres sh -c \
  'dropdb -U "$POSTGRES_USER" --force --if-exists "$POSTGRES_DB" && createdb -U "$POSTGRES_USER" "$POSTGRES_DB"'

log "restoring into $ENV_NAME"
# shellcheck disable=SC2016 # expanded inside the container
app_compose exec -T postgres sh -c 'psql -q -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB"' \
  <"$tmp/restore.sql" >/dev/null

log "starting api"
app_compose up -d --wait api

log "restore done"
