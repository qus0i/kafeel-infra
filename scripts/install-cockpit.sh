#!/usr/bin/env bash
# Installs Cockpit (web panel for the server itself: CPU/memory/disk, system
# logs, services, updates, a terminal) and binds it to 127.0.0.1:9090 only.
# Reach it through an SSH tunnel; see docs/runbook.md "Admin panels".
#
# Run as root (or with sudo) on the server. Safe to run again.
# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

[[ $EUID -eq 0 ]] || die "run as root: sudo $0"

log "installing cockpit (without NetworkManager, which would fight netplan)"
export DEBIAN_FRONTEND=noninteractive
apt-get update -q
apt-get install -y -q --no-install-recommends cockpit cockpit-packagekit

log "binding cockpit to 127.0.0.1:9090"
install -d -m 755 /etc/systemd/system/cockpit.socket.d
cat >/etc/systemd/system/cockpit.socket.d/listen.conf <<'EOF'
[Socket]
ListenStream=
ListenStream=127.0.0.1:9090
EOF

# Root logins are refused; sign in as the deploy user and use "Administrative access".
install -d -m 755 /etc/cockpit
if [[ ! -f /etc/cockpit/disallowed-users ]] || ! grep -qx root /etc/cockpit/disallowed-users; then
  echo root >>/etc/cockpit/disallowed-users
fi

systemctl daemon-reload
systemctl enable --now cockpit.socket
systemctl restart cockpit.socket

# A here-string, not a pipe: with pipefail, `ss | grep -q` can report "no match"
# when grep exits early, and an exposed Cockpit would go unnoticed.
if grep -qvE '^$|127\.0\.0\.1:9090' <<<"$(ss -ltnH 'sport = :9090')"; then
  die "cockpit is listening on something other than 127.0.0.1:9090"
fi
log "cockpit ready on 127.0.0.1:9090 (tunnel: ssh -N -L 9090:127.0.0.1:9090 <server>)"
