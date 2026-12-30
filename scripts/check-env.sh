#!/usr/bin/env bash
# Checks an environment's env files before going live: no placeholder left,
# required keys present, production secrets different from staging.
#   scripts/check-env.sh production
#   scripts/check-env.sh staging
# Prints only key names, never values. Exit code 1 when something must be fixed.
# scripts/deploy.sh runs it before every production deploy.
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

require_env "${1:-}"
APP_DIR="$INFRA_DIR/compose/app"
API_FILE="$APP_DIR/$ENV_NAME.api.env"
EDGE_FILE="$INFRA_DIR/compose/edge/edge.env"

errors=0
warnings=0
err() { printf '  ERROR  %s\n' "$*"; errors=$((errors + 1)); }
warn() { printf '  warn   %s\n' "$*"; warnings=$((warnings + 1)); }

[[ -f "$API_FILE" ]] || die "missing $API_FILE (copy it from $ENV_NAME.api.env.example)"

val() { get_env_var "$API_FILE" "$1"; }
need() { [[ -n "$(val "$1")" ]] || err "$1 is empty"; }
pair() {
  local a b
  a="$(val "$1")" b="$(val "$2")"
  if [[ -n "$a" && -z "$b" ]] || [[ -z "$a" && -n "$b" ]]; then
    err "$1 and $2 must be set together"
  fi
}

echo "== $ENV_NAME"

for f in "$ENV_FILE" "$API_FILE" "$EDGE_FILE"; do
  [[ -f "$f" ]] || continue
  name="${f#"$INFRA_DIR"/}"
  # Placeholders from the *.example files.
  while IFS= read -r key; do
    err "$name: $key still has the example value"
  done < <(grep -E '^[A-Z0-9_]+=.*(change-me|change_me|example\.com|APIxxxxxxxx|age1xxxx)' "$f" | cut -d= -f1)
  perms="$(stat -c '%a' "$f")"
  [[ "$perms" == "600" ]] || warn "$name: permissions are $perms, should be 600 (chmod 600)"
done

# Sign-in
secret="$(val BETTER_AUTH_SECRET)"
((${#secret} >= 32)) || err "BETTER_AUTH_SECRET must be at least 32 characters (openssl rand -base64 32)"
[[ "$(val BETTER_AUTH_URL)" == https://* ]] || err "BETTER_AUTH_URL must start with https://"

# Sending app updates (runbook section 14)
token="$(val RELEASE_TOKEN)"
[[ -z "$token" ]] || ((${#token} >= 32)) || err "RELEASE_TOKEN must be at least 32 characters (openssl rand -base64 32)"
[[ -n "$token" ]] || warn "RELEASE_TOKEN is empty: no update notifications, and new app builds cannot be published"

# Pairs that only work together
pair FILES_URL FILES_SIGNING_KEY
pair GOOGLE_CLIENT_ID GOOGLE_CLIENT_SECRET
pair LIVEKIT_API_KEY LIVEKIT_API_SECRET
pair AZURE_TRANSLATOR_KEY AZURE_TRANSLATOR_REGION
pair GOOGLE_PLAY_SERVICE_ACCOUNT GOOGLE_PLAY_RTDN_TOKEN

if [[ "$ENV_NAME" == "production" ]]; then
  # Real users: these features must work from day one.
  need FILES_URL
  need FILES_SIGNING_KEY
  need RESEND_API_KEY
  need EMAIL_FROM
  need LIVEKIT_URL
  need LIVEKIT_API_KEY
  need SUPPORT_EMAIL
  need LEGAL_OPERATOR
  [[ "$(val BILLING_GATEWAY)" != "sandbox" ]] || err "BILLING_GATEWAY=sandbox is not allowed in production"

  # Production must not share secrets with staging.
  staging_api="$APP_DIR/staging.api.env"
  staging_env="$APP_DIR/staging.env"
  if [[ -f "$staging_api" ]]; then
    for key in BETTER_AUTH_SECRET FILES_SIGNING_KEY RELEASE_TOKEN; do
      v="$(val "$key")"
      [[ -z "$v" || "$v" != "$(get_env_var "$staging_api" "$key")" ]] || err "$key is the same as staging"
    done
  fi
  if [[ -f "$staging_env" ]]; then
    [[ "$(get_env_var "$ENV_FILE" POSTGRES_PASSWORD)" != "$(get_env_var "$staging_env" POSTGRES_PASSWORD)" ]] \
      || err "POSTGRES_PASSWORD is the same as staging"
  fi
fi

# The edge stack (Caddy, LiveKit) serves both environments. A floating LiveKit
# tag would change the media server on any restart that pulls.
if [[ -f "$EDGE_FILE" && "$(get_env_var "$EDGE_FILE" LIVEKIT_VERSION)" == "latest" ]]; then
  msg="compose/edge/edge.env: LIVEKIT_VERSION is latest; set a release such as v1.13.11 (runbook section 9)"
  if [[ "$ENV_NAME" == "production" ]]; then err "$msg"; else warn "$msg"; fi
fi

# Optional features: only a note when off.
[[ -n "$(val GOOGLE_CLIENT_ID)" ]] || warn "Google sign-in is off (GOOGLE_CLIENT_ID empty)"
[[ -n "$(val AZURE_TRANSLATOR_KEY)" ]] || warn "chat translation is off (AZURE_TRANSLATOR_KEY empty)"
[[ -n "$(val GOOGLE_TRANSLATE_API_KEY)" ]] || warn "Oromo/Twi translation is off (GOOGLE_TRANSLATE_API_KEY empty)"
[[ -n "$(val GEMINI_API_KEY)" ]] || warn "listening to chat messages is off (GEMINI_API_KEY empty)"
[[ -n "$(val APPLE_APP_ID)" ]] || warn "App Store subscriptions are off (APPLE_APP_ID empty)"
[[ -n "$(val GOOGLE_PLAY_SERVICE_ACCOUNT)" ]] || warn "Google Play subscriptions are off (GOOGLE_PLAY_SERVICE_ACCOUNT empty)"
[[ -n "$(val APPLE_TEAM_ID)" ]] || warn "Apple token revoke on account deletion is off (APPLE_TEAM_ID empty)"

echo "== $errors error(s), $warnings warning(s)"
((errors == 0))
