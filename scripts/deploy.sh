#!/usr/bin/env bash
# Deploy an API image tag to one environment: pull, migrate, restart.
#   scripts/deploy.sh staging sha-1a2b3c4
#   scripts/deploy.sh production v1.0.0
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

require_env "${1:-}"
TAG="${2:-}"
[[ -n "$TAG" ]] || die "usage: deploy.sh <staging|production> <image-tag>"

export API_TAG="$TAG"

log "pulling $TAG for $ENV_NAME"
app_compose --profile migrate pull api migrate

log "starting database"
app_compose up -d --wait postgres

log "running migrations"
app_compose --profile migrate run --rm migrate

log "starting api"
app_compose up -d --wait api

# Remember the deployed tag so a plain `up -d` after a reboot keeps it.
sed -i "s/^API_TAG=.*/API_TAG=$TAG/" "$ENV_FILE"
log "deployed $TAG to $ENV_NAME"
