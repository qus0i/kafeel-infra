#!/usr/bin/env bash
# Remove an admin's authenticator app when the phone and the backup codes are
# both lost, and sign that admin out everywhere. At the next sign-in with the
# password, the app asks the admin to set up the authenticator app again.
#   scripts/reset-admin-2fa.sh production admin@example.com
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

require_env "${1:-}"
EMAIL="${2:-}"
[[ -n "$EMAIL" ]] || die 'usage: reset-admin-2fa.sh <staging|production> <email>'

app_compose run --rm --no-deps api node dist/reset-admin-2fa.js --email "$EMAIL"
log "two-factor sign-in reset for $EMAIL in $ENV_NAME"
