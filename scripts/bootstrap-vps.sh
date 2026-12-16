#!/usr/bin/env bash
# One-time hardening and setup of a fresh Ubuntu 24.04 VPS. Run as root:
#   SSH_PORT=2222 DEPLOY_USER=deploy DEPLOY_PUBKEY="ssh-ed25519 AAAA..." bash scripts/bootstrap-vps.sh
# Optional: DEPLOY_SUDO_NOPASSWD=1 lets the deploy user use sudo without a
# password (for unattended runs; SSH stays key-only). Without it the script asks
# for a sudo password. Safe to run again.
# Keep your current SSH session open until you have logged in on the new port.
set -euo pipefail

SSH_PORT="${SSH_PORT:?set SSH_PORT (a non-default port, e.g. 2222)}"
DEPLOY_USER="${DEPLOY_USER:-deploy}"
DEPLOY_PUBKEY="${DEPLOY_PUBKEY:?set DEPLOY_PUBKEY to your public SSH key}"
DEPLOY_SUDO_NOPASSWD="${DEPLOY_SUDO_NOPASSWD:-0}"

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
# SSH stays key-only; a password is only ever asked by sudo, since root login is
# turned off below and the deploy user is the way in for admin tasks.
if [[ "$DEPLOY_SUDO_NOPASSWD" == "1" ]]; then
  echo "$DEPLOY_USER ALL=(ALL) NOPASSWD:ALL" >"/etc/sudoers.d/90-$DEPLOY_USER"
  chmod 440 "/etc/sudoers.d/90-$DEPLOY_USER"
  visudo -cf "/etc/sudoers.d/90-$DEPLOY_USER"
elif passwd -S "$DEPLOY_USER" | awk '{exit ($2 == "P") ? 0 : 1}'; then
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
AuthenticationMethods publickey
MaxAuthTries 3
LoginGraceTime 30
X11Forwarding no
AllowUsers $DEPLOY_USER
CONF
# Ubuntu 24.04 uses socket activation; make the socket listen on the new port too.
if systemctl is-enabled ssh.socket >/dev/null 2>&1; then
  mkdir -p /etc/systemd/system/ssh.socket.d
  printf '[Socket]\nListenStream=\nListenStream=%s\n' "$SSH_PORT" >/etc/systemd/system/ssh.socket.d/10-kafeel.conf
  systemctl daemon-reload
  systemctl restart ssh.socket
fi
# With socket activation /run/sshd may not exist yet, and sshd -t needs it.
install -d -m 755 /run/sshd
sshd -t
systemctl restart ssh

echo "== firewall"
# Note: Docker publishes container ports past ufw. Only the edge stack publishes
# ports (80, 443, LiveKit); Postgres and the APIs publish none.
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

echo "== swap (${SWAP_SIZE:-2G})"
# grep reads a here-string, not a pipe: with pipefail, `swapon | grep -q` can
# fail when grep exits early, and a second swap file would be made.
if ! grep -q . <<<"$(swapon --show)"; then
  fallocate -l "${SWAP_SIZE:-2G}" /swapfile
  chmod 600 /swapfile
  mkswap /swapfile
  swapon /swapfile
  grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' >>/etc/fstab
  echo 'vm.swappiness=10' >/etc/sysctl.d/90-kafeel-swap.conf
  sysctl -p /etc/sysctl.d/90-kafeel-swap.conf
fi

echo "== folders"
install -d -m 750 -o "$DEPLOY_USER" -g "$DEPLOY_USER" /opt/kafeel
install -d -m 700 /opt/kafeel/certs /etc/kafeel

echo
echo "Done. Before closing this session, test in a new terminal:"
echo "  ssh -p $SSH_PORT $DEPLOY_USER@<server-ip>"
echo "  sudo -v    # confirms the sudo password works"
