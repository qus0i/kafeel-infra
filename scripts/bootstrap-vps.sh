#!/usr/bin/env bash
# One-time hardening and setup of a fresh Ubuntu 24.04 VPS. Run as root:
#   SSH_PORT=2222 DEPLOY_USER=deploy DEPLOY_PUBKEY="ssh-ed25519 AAAA..." bash scripts/bootstrap-vps.sh
# Keep your current SSH session open until you have logged in on the new port.
set -euo pipefail

SSH_PORT="${SSH_PORT:?set SSH_PORT (a non-default port, e.g. 2222)}"
DEPLOY_USER="${DEPLOY_USER:-deploy}"
DEPLOY_PUBKEY="${DEPLOY_PUBKEY:?set DEPLOY_PUBKEY to your public SSH key}"

[[ $EUID -eq 0 ]] || { echo "run as root" >&2; exit 1; }

echo "== packages"
apt-get update
DEBIAN_FRONTEND=noninteractive apt-get -y upgrade
DEBIAN_FRONTEND=noninteractive apt-get -y install \
  ca-certificates curl git ufw fail2ban unattended-upgrades age rclone

echo "== automatic security updates"
dpkg-reconfigure -f noninteractive unattended-upgrades

echo "== docker"
if ! command -v docker >/dev/null; then
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $(. /etc/os-release && echo "$VERSION_CODENAME") stable" \
    >/etc/apt/sources.list.d/docker.list
  apt-get update
  apt-get -y install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
fi

echo "== deploy user"
if ! id "$DEPLOY_USER" >/dev/null 2>&1; then
  adduser --disabled-password --gecos "" "$DEPLOY_USER"
fi
usermod -aG docker,sudo "$DEPLOY_USER"
# SSH stays key-only; this password is only asked by sudo, since root login is
# turned off below and the deploy user is the way in for admin tasks.
if passwd -S "$DEPLOY_USER" | awk '{exit ($2 == "P") ? 0 : 1}'; then
  echo "$DEPLOY_USER already has a sudo password"
else
  echo "Set a sudo password for $DEPLOY_USER (keep it in your password manager):"
  passwd "$DEPLOY_USER"
fi
install -d -m 700 -o "$DEPLOY_USER" -g "$DEPLOY_USER" "/home/$DEPLOY_USER/.ssh"
echo "$DEPLOY_PUBKEY" >"/home/$DEPLOY_USER/.ssh/authorized_keys"
chown "$DEPLOY_USER:$DEPLOY_USER" "/home/$DEPLOY_USER/.ssh/authorized_keys"
chmod 600 "/home/$DEPLOY_USER/.ssh/authorized_keys"

echo "== ssh: key only, no root, port $SSH_PORT"
cat >/etc/ssh/sshd_config.d/10-kafeel.conf <<CONF
Port $SSH_PORT
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
CONF
# Ubuntu 24.04 uses socket activation; make the socket listen on the new port too.
if systemctl is-enabled ssh.socket >/dev/null 2>&1; then
  mkdir -p /etc/systemd/system/ssh.socket.d
  printf '[Socket]\nListenStream=\nListenStream=%s\n' "$SSH_PORT" >/etc/systemd/system/ssh.socket.d/10-kafeel.conf
  systemctl daemon-reload
  systemctl restart ssh.socket
fi
sshd -t
systemctl restart ssh

echo "== firewall"
ufw default deny incoming
ufw default allow outgoing
ufw allow "$SSH_PORT/tcp"
ufw allow 80/tcp
ufw allow 443/tcp
ufw allow 443/udp
ufw allow 7881/tcp   # LiveKit media over TCP
ufw allow 7882/udp   # LiveKit media over UDP
ufw allow 3478/udp   # LiveKit TURN
ufw --force enable

echo "== fail2ban"
cat >/etc/fail2ban/jail.d/sshd.local <<CONF
[sshd]
enabled = true
port = $SSH_PORT
maxretry = 5
bantime = 1h
CONF
systemctl enable --now fail2ban
systemctl restart fail2ban

echo "== folders"
install -d -m 750 -o "$DEPLOY_USER" -g "$DEPLOY_USER" /opt/kafeel
install -d -m 700 /opt/kafeel/certs /etc/kafeel

echo
echo "Done. Before closing this session, test in a new terminal:"
echo "  ssh -p $SSH_PORT $DEPLOY_USER@<server-ip>"
echo "  sudo -v    # confirms the sudo password works"
