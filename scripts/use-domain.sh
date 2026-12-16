#!/usr/bin/env bash
# Moves the server from the temporary sslip.io names to the real domain.
#   scripts/use-domain.sh example.com --check   # only check, change nothing
#   scripts/use-domain.sh example.com           # check, then switch
#
# Needs first (runbook section 1): the domain in Cloudflare with the DNS records,
# SSL mode "Full (strict)", and the Cloudflare Origin Certificate saved as
# origin.pem / origin-key.pem in ORIGIN_CERT_DIR.
#
# It then: points Caddy at the domain (CADDYFILE=Caddyfile), turns on LiveKit's
# TURN for rtc.<domain>, updates the URLs in each <env>.api.env, restarts the
# edge stack and the running APIs, and checks the health URLs.
# Every changed env file is copied to <file>.bak-<time> first.
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

DOMAIN="${1:-}"
MODE="${2:-}"
[[ "$DOMAIN" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]] \
  || die "usage: use-domain.sh <domain> [--check]   (lower case, e.g. example.com)"
[[ -z "$MODE" || "$MODE" == "--check" ]] || die "unknown option $MODE"

EDGE_FILE="$INFRA_DIR/compose/edge/edge.env"
[[ -f "$EDGE_FILE" ]] || die "missing $EDGE_FILE"
CERT_DIR="$(get_env_var "$EDGE_FILE" ORIGIN_CERT_DIR)"
CERT_DIR="${CERT_DIR:-/opt/kafeel/certs}"

problems=0
bad() { log "NOT READY: $*"; problems=$((problems + 1)); }
ok() { log "ok: $*"; }

log "checking $DOMAIN"

# 1. Origin certificate for *.domain
if [[ -f "$CERT_DIR/origin.pem" && -f "$CERT_DIR/origin-key.pem" ]]; then
  if grep -qF "*.$DOMAIN" <<<"$(openssl x509 -in "$CERT_DIR/origin.pem" -noout -ext subjectAltName 2>/dev/null)"; then
    ok "origin certificate covers *.$DOMAIN"
  else
    bad "$CERT_DIR/origin.pem is not for *.$DOMAIN"
  fi
  openssl x509 -in "$CERT_DIR/origin.pem" -noout -checkend 2592000 >/dev/null \
    || bad "origin certificate expires within 30 days"
else
  bad "origin.pem / origin-key.pem missing in $CERT_DIR (runbook section 1, step 4)"
fi

# 2. DNS. Proxied names resolve to Cloudflare, rtc must resolve to this server.
for host in api staging-api status; do
  if getent ahostsv4 "$host.$DOMAIN" >/dev/null; then
    ok "$host.$DOMAIN resolves"
  else
    bad "$host.$DOMAIN does not resolve (add the DNS record, Proxied)"
  fi
done
rtc_ip="$(getent ahostsv4 "rtc.$DOMAIN" | awk 'NR==1 {print $1}' || true)"
if [[ -z "$rtc_ip" ]]; then
  bad "rtc.$DOMAIN does not resolve (add the DNS record, DNS only)"
elif grep -qF "inet $rtc_ip/" <<<"$(ip -4 addr show)"; then
  ok "rtc.$DOMAIN points to this server"
else
  bad "rtc.$DOMAIN points to $rtc_ip, not to this server (it must be DNS only, grey cloud)"
fi

# 3. Let's Encrypt contact for the rtc certificate
[[ -n "$(get_env_var "$EDGE_FILE" ACME_EMAIL)" ]] || bad "ACME_EMAIL is empty in compose/edge/edge.env"

if ((problems > 0)); then
  die "$problems problem(s); nothing was changed"
fi
if [[ "$MODE" == "--check" ]]; then
  log "all checks passed; run again without --check to switch"
  exit 0
fi

stamp="$(date -u +%Y%m%dT%H%M%SZ)"
backup() { cp -p "$1" "$1.bak-$stamp"; }

log "switching edge to $DOMAIN"
backup "$EDGE_FILE"
set_env_var "$EDGE_FILE" DOMAIN "$DOMAIN"
set_env_var "$EDGE_FILE" CADDYFILE Caddyfile
set_env_var "$EDGE_FILE" LIVEKIT_TURN_ENABLED true
set_env_var "$EDGE_FILE" LIVEKIT_TURN_DOMAIN "rtc.$DOMAIN"

for env in staging production; do
  api_file="$INFRA_DIR/compose/app/$env.api.env"
  [[ -f "$api_file" ]] || continue
  if [[ "$env" == "production" ]]; then prefix=""; else prefix="staging-"; fi
  log "updating URLs in $env.api.env"
  backup "$api_file"
  set_env_var "$api_file" BETTER_AUTH_URL "https://${prefix}api.$DOMAIN"
  set_env_var "$api_file" LIVEKIT_URL "wss://rtc.$DOMAIN"
  # Only move FILES_URL once the Worker has its custom domain (runbook section 6).
  files_url="https://${prefix}files.$DOMAIN"
  if curl -fsS -m 10 -o /dev/null "$files_url/health"; then
    set_env_var "$api_file" FILES_URL "$files_url"
  else
    log "note: $files_url/health does not answer yet, FILES_URL left as it is"
  fi
done

log "restarting the edge stack"
docker compose -p kafeel-edge -f "$INFRA_DIR/compose/edge/compose.yml" --env-file "$EDGE_FILE" up -d --force-recreate

for env in staging production; do
  [[ -f "$INFRA_DIR/compose/app/$env.env" ]] || continue
  require_env "$env"
  if [[ -n "$(app_compose ps -q api 2>/dev/null)" ]]; then
    log "restarting $env api with the new URLs"
    app_compose up -d --wait --force-recreate api
  fi
done

log "waiting for certificates"
sleep 15
for url in "https://staging-api.$DOMAIN/health" "https://api.$DOMAIN/health" "https://rtc.$DOMAIN"; do
  if curl -fsS -m 15 -o /dev/null "$url"; then ok "$url"; else log "check by hand: $url does not answer yet"; fi
done

log "done. Old env files are kept as *.bak-$stamp. Next: runbook section 13, step 5."
