#!/usr/bin/env bash
# Build the API image on this server from the kafeel-platform repository, for use
# before images are published to a registry.
#   scripts/build-api.sh            # latest main
#   scripts/build-api.sh <git-ref>  # a branch, tag or commit
# Prints the image tag (sha-<short commit>) on the last line. Deploy it with:
#   scripts/deploy.sh staging <tag>   (with API_IMAGE=kafeel-api in the env file)
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

REF="${1:-main}"
REPO_URL="${PLATFORM_REPO_URL:-https://github.com/qus0i/kafeel-platform.git}"
SRC="${PLATFORM_DIR:-/opt/kafeel/platform}"

if [[ -d "$SRC/.git" ]]; then
  git -C "$SRC" fetch --quiet origin
else
  git clone --quiet "$REPO_URL" "$SRC"
fi
git -C "$SRC" checkout --quiet --detach "origin/$REF" 2>/dev/null \
  || git -C "$SRC" checkout --quiet --detach "$REF"

TAG="sha-$(git -C "$SRC" rev-parse --short=7 HEAD)"
log "building kafeel-api:$TAG from $REF"
docker build --quiet -f "$SRC/apps/api/Dockerfile" -t "kafeel-api:$TAG" "$SRC" >/dev/null
log "built kafeel-api:$TAG"
echo "$TAG"
