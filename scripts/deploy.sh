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

if [[ "$ENV_NAME" == "production" ]]; then
  "$INFRA_DIR/scripts/check-env.sh" production \
    || die "fix the errors above first (scripts/check-env.sh production)"
fi

API_IMAGE="$(sed -n 's/^API_IMAGE=//p' "$ENV_FILE")"
if [[ "$API_IMAGE" == */* ]]; then
  log "pulling $TAG for $ENV_NAME"
  app_compose --profile migrate pull api migrate
else
  # A local image built by scripts/build-api.sh: nothing to pull.
  docker image inspect "$API_IMAGE:$TAG" >/dev/null 2>&1 \
    || die "image $API_IMAGE:$TAG not found; build it with scripts/build-api.sh"
fi

log "starting database"
app_compose up -d --wait postgres

log "running migrations"
app_compose --profile migrate run --rm migrate

log "starting api"
app_compose up -d --wait api

# Remember the deployed tag so a plain `up -d` after a reboot keeps it.
sed -i "s/^API_TAG=.*/API_TAG=$TAG/" "$ENV_FILE"
log "deployed $TAG to $ENV_NAME"
