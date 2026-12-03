#!/usr/bin/env bash
# Bootstrap a blank Fedora Server for this stack. Safe to re-run.
# Usage: ./init.sh        (run as your normal user; it uses sudo)
set -euo pipefail

cd "$(dirname "$0")"

if [[ $EUID -eq 0 ]]; then
  echo "Run as your normal user, not root (it uses sudo where needed)." >&2
  exit 1
fi

log() { printf '\n==> %s\n' "$*"; }

# ---------------------------------------------------------------- base packages
log "Updating system and installing base packages"
sudo dnf -y upgrade --refresh
sudo dnf -y install dnf-plugins-core git curl firewalld policycoreutils-python-utils \
  tmux htop

# ---------------------------------------------------------------- container engine
# Docker CE from Docker's repo. If that repo doesn't support this Fedora release yet,
# fall back to Fedora's own moby-engine + compose.
install_docker() {
  if ! command -v docker >/dev/null 2>&1; then
    log "Installing Docker CE"
    sudo dnf config-manager addrepo \
      --from-repofile=https://download.docker.com/linux/fedora/docker-ce.repo \
      --overwrite 2>/dev/null || true
    if sudo dnf -y install docker-ce docker-ce-cli containerd.io \
        docker-buildx-plugin docker-compose-plugin; then
      return
    fi
    log "Docker's repo failed for this release; falling back to Fedora's moby-engine"
    sudo rm -f /etc/yum.repos.d/docker-ce.repo
    sudo dnf -y install moby-engine docker-compose
  fi
}
install_docker

sudo systemctl enable --now docker
if ! id -nG "$USER" | grep -qw docker; then
  sudo usermod -aG docker "$USER"
  NEED_RELOGIN=1
fi

# ---------------------------------------------------------------- kernel / VPN prerequisites
log "Loading TUN module (needed by gluetun)"
sudo modprobe tun
echo tun | sudo tee /etc/modules-load.d/tun.conf >/dev/null

# ---------------------------------------------------------------- .env and paths
if [[ ! -f .env ]]; then
  cp .env.example .env
  chmod 600 .env
  log "Created .env from .env.example. Fill it in, then re-run this script to create folders."
  FILL_ENV=1
fi

# Generate fixed *arr API keys if blank (32 hex chars)
# *arr keys are 32 hex chars; Recyclarr's server key must be >= 32 chars (we use 64).
for k in PROWLARR_API_KEY SONARR_API_KEY RADARR_API_KEY RECYCLARR_API_KEY; do
  n=16; [[ $k == RECYCLARR_API_KEY ]] && n=32
  if ! grep -Eq "^${k}=.+" .env; then
    if grep -q "^${k}=" .env; then
      sed -i "s|^${k}=.*|${k}=$(openssl rand -hex $n)|" .env
    else
      echo "${k}=$(openssl rand -hex $n)" >> .env
    fi
  fi
done

# shellcheck disable=SC1091
set -a; source .env; set +a

PUID="${PUID:-1000}"; PGID="${PGID:-1000}"
CONFIG_ROOT="${CONFIG_ROOT:-/srv/homeserver/config}"
DATA_ROOT="${DATA_ROOT:-/srv/media}"
PHOTOS_ROOT="${PHOTOS_ROOT:-/srv/photos}"

log "Creating data folders"
sudo mkdir -p "$CONFIG_ROOT" \
  "$DATA_ROOT"/usenet/{incomplete,complete} \
  "$DATA_ROOT"/media/{tv,movies} \
  "$PHOTOS_ROOT"
sudo chown -R "$PUID:$PGID" "$CONFIG_ROOT" "$DATA_ROOT" "$PHOTOS_ROOT"

# ---------------------------------------------------------------- firewall
log "Configuring firewalld"
sudo systemctl enable --now firewalld
if [[ "${IMMICH_BIND_IP:-0.0.0.0}" != "127.0.0.1" ]]; then
  sudo firewall-cmd --permanent --add-port=2283/tcp   # Immich LAN URL for the phone app
fi
sudo firewall-cmd --reload
# Docker manages its own rules for published ports; the other apps are bound to
# 127.0.0.1 by BIND_IP, so they are not reachable from the LAN regardless.

# ---------------------------------------------------------------- SELinux check
if [[ "$(getenforce)" != "Enforcing" ]]; then
  echo "WARNING: SELinux is $(getenforce). The stack expects Enforcing (volumes use :z)."
fi

# ---------------------------------------------------------------- done
log "Done"
if [[ "${FILL_ENV:-0}" == 1 ]]; then
  echo "1. Edit .env (VPN keys, Cloudflare token, Immich + backup credentials)."
  echo "2. Re-run ./init.sh to create the folders with your chosen paths."
else
  echo "Start the stack with:  docker compose up -d"
fi
if [[ "${NEED_RELOGIN:-0}" == 1 ]]; then
  echo "You were added to the 'docker' group. Log out and back in (or run 'newgrp docker') first."
fi
