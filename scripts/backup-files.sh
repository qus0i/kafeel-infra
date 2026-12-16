#!/usr/bin/env bash
# Daily copy of the private files bucket (receipt images) to the backup bucket.
#   scripts/backup-files.sh production
# Uses `rclone copy`, not `sync`, so a deletion in the source is not mirrored
# straight away. Old copies are pruned by the retention job in the API.
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

require_env "${1:-}"
load_backup_config
: "${BACKUP_REMOTE:?}" "${FILES_REMOTE_PREFIX:?}"

src="$FILES_REMOTE_PREFIX-$ENV_NAME"
log "copying $src to backup"
rclone copy "$src" "$BACKUP_REMOTE/files/$ENV_NAME" --fast-list
log "files backup done"
push_var="PUSH_URL_FILES_${ENV_NAME^^}"
report_ok "${!push_var:-}"
