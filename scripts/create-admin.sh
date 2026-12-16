#!/usr/bin/env bash
# Create an admin account. Admins sign in through the sponsor app and never come
# from public sign-up; the first sign-in sets up the authenticator app (runbook 4).
#   scripts/create-admin.sh production admin@example.com "Admin Name"
# Asks for the password (at least 12 characters) on the terminal.
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

require_env "${1:-}"
EMAIL="${2:-}"
NAME="${3:-}"
[[ -n "$EMAIL" && -n "$NAME" ]] || die 'usage: create-admin.sh <staging|production> <email> "<name>"'

read -r -s -p "Password for $EMAIL (min 12 characters): " ADMIN_PASSWORD
echo
[[ ${#ADMIN_PASSWORD} -ge 12 ]] || die "password must be at least 12 characters"

# Passed by name only (-e VAR), so the password never appears in the process list.
export ADMIN_PASSWORD
app_compose run --rm --no-deps -e ADMIN_PASSWORD api \
  node dist/create-admin.js --email "$EMAIL" --name "$NAME"
log "admin $EMAIL created in $ENV_NAME"
