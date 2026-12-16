#!/usr/bin/env bash
# Daily encrypted database backup to a separate R2 bucket.
#   scripts/backup-db.sh production
#
# Needs on the server:
#   - age (https://github.com/FiloSottile/age) and the PUBLIC key in $BACKUP_AGE_RECIPIENT.
#     The private key is kept off the server.
#   - rclone; the "r2" remote comes from the R2_* keys in backup.env.
# Settings come from /etc/kafeel/backup.env (see backup.env.example).
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

require_env "${1:-}"
load_backup_config
: "${BACKUP_AGE_RECIPIENT:?}" "${BACKUP_REMOTE:?}"
KEEP="${BACKUP_KEEP:-14}"

stamp="$(date -u +%Y%m%dT%H%M%SZ)"
name="db-$ENV_NAME-$stamp.sql.gz.age"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

log "dumping $ENV_NAME database"
# shellcheck disable=SC2016 # expanded inside the container
app_compose exec -T postgres sh -c 'pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB" --no-owner' \
  | gzip -9 \
  | age -r "$BACKUP_AGE_RECIPIENT" >"$tmp/$name"

[[ -s "$tmp/$name" ]] || die "backup file is empty"

log "uploading $name"
rclone copyto "$tmp/$name" "$BACKUP_REMOTE/db/$ENV_NAME/$name"

log "keeping the newest $KEEP backups"
rclone lsf "$BACKUP_REMOTE/db/$ENV_NAME/" --files-only \
  | sort -r \
  | tail -n +"$((KEEP + 1))" \
  | while read -r old; do
      log "deleting $old"
      rclone deletefile "$BACKUP_REMOTE/db/$ENV_NAME/$old"
    done

log "backup done"
# e.g. PUSH_URL_DB_PRODUCTION in backup.env: Uptime Kuma alerts when it goes quiet.
push_var="PUSH_URL_DB_${ENV_NAME^^}"
report_ok "${!push_var:-}"
