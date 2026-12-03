#!/usr/bin/env bash
# Bootstrap / update a Fedora Server for this stack. Safe to re-run on a live server:
# it never overwrites values in .env, never re-owns the Immich database, and finishes
# by applying the stack with `docker compose up -d`.
# Usage: ./init.sh        (run as your normal user; it uses sudo)
set -euo pipefail

cd "$(dirname "$0")"

if [[ $EUID -eq 0 ]]; then
  echo "Run as your normal user, not root (it uses sudo where needed)." >&2
  exit 1
fi

log()  { printf '\n==> %s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }

# ---------------------------------------------------------------- base packages
FRESH=0
command -v docker >/dev/null 2>&1 || FRESH=1
log "Installing base packages"
[[ $FRESH == 1 ]] && sudo dnf -y upgrade --refresh
sudo dnf -y install dnf-plugins-core git curl openssl firewalld pciutils \
  policycoreutils-python-utils tmux htop

# ---------------------------------------------------------------- container engine
# Docker CE from Docker's repo; fall back to Fedora's moby-engine if unsupported.
if [[ $FRESH == 1 ]]; then
  log "Installing Docker"
  sudo dnf config-manager addrepo \
    --from-repofile=https://download.docker.com/linux/fedora/docker-ce.repo \
    --overwrite 2>/dev/null || true
  if ! sudo dnf -y install docker-ce docker-ce-cli containerd.io \
      docker-buildx-plugin docker-compose-plugin; then
    log "Docker's repo failed for this release; falling back to Fedora's moby-engine"
    sudo rm -f /etc/yum.repos.d/docker-ce.repo
    sudo dnf -y install moby-engine docker-compose
  fi
fi
sudo systemctl enable --now docker
if ! id -nG "$USER" | grep -qw docker; then
  sudo usermod -aG docker "$USER"
  NEED_RELOGIN=1
fi

# ---------------------------------------------------------------- kernel / SELinux
log "Loading TUN module (needed by gluetun)"
sudo modprobe tun
echo tun | sudo tee /etc/modules-load.d/tun.conf >/dev/null
# Lets containers use GPU device nodes under SELinux enforcing.
sudo setsebool -P container_use_devices 1 || warn "could not set container_use_devices"
if [[ "$(getenforce)" != "Enforcing" ]]; then
  warn "SELinux is $(getenforce); the stack expects Enforcing (volumes use :z)."
fi

# ---------------------------------------------------------------- .env
if [[ ! -f .env ]]; then
  cp .env.example .env
  chmod 600 .env
  log "Created .env from .env.example. Fill it in, then re-run this script."
  FILL_ENV=1
fi
[[ -n "$(tail -c1 .env)" ]] && echo >> .env   # ensure trailing newline

# .env is read by docker compose, NOT sourced by bash, so parse it by hand ($ is literal).
envget() { grep -E "^$1=" .env | tail -1 | cut -d= -f2- || true; }
# Add a key only if it's missing; never overwrite what you set.
env_default() { grep -q "^$1=" .env || echo "$1=$2" >> .env; }
# Set a key unconditionally (for values this script manages).
env_set() {
  if grep -q "^$1=" .env; then sed -i "s|^$1=.*|$1=$2|" .env; else echo "$1=$2" >> .env; fi
}

# Settings added in later versions of this repo
env_default IMMICH_BIND_IP 0.0.0.0
env_default JELLYFIN_BIND_IP 0.0.0.0
env_default GPU auto
env_default COMPOSE_FILE docker-compose.yml

# Fixed API keys: *arr keys are 32 hex chars; Recyclarr's server key must be >= 32 (we use 64).
for k in PROWLARR_API_KEY SONARR_API_KEY RADARR_API_KEY RECYCLARR_API_KEY; do
  n=16; [[ $k == RECYCLARR_API_KEY ]] && n=32
  [[ -n "$(envget $k)" ]] || env_set "$k" "$(openssl rand -hex $n)"
done

# A single $ in a value is treated by compose as a variable and silently cut short.
BAD_VARS="$(grep -P '^[A-Za-z_]+=(?:[^$]|\$\$)*\$(?!\$)' .env | cut -d= -f1 || true)"
if [[ -n "$BAD_VARS" ]]; then
  warn "these .env variables contain a single '\$' that docker compose will mangle (write \$\$):"
  sed 's/^/   /' <<<"$BAD_VARS" >&2
fi

PUID="$(envget PUID)";             PUID="${PUID:-1000}"
PGID="$(envget PGID)";             PGID="${PGID:-1000}"
CONFIG_ROOT="$(envget CONFIG_ROOT)"; CONFIG_ROOT="${CONFIG_ROOT:-/srv/homeserver/config}"
DATA_ROOT="$(envget DATA_ROOT)";     DATA_ROOT="${DATA_ROOT:-/srv/media}"
PHOTOS_ROOT="$(envget PHOTOS_ROOT)"; PHOTOS_ROOT="${PHOTOS_ROOT:-/srv/photos}"

# ---------------------------------------------------------------- folders
log "Creating data folders"
sudo mkdir -p "$CONFIG_ROOT" \
  "$DATA_ROOT"/usenet/{incomplete,complete} \
  "$DATA_ROOT"/media/{tv,movies} \
  "$PHOTOS_ROOT"

# Only re-own folders that aren't already right (fast on a big library), and never
# touch immich-db: Postgres owns its data as its own container user, not PUID.
own() { [[ "$(stat -c %u:%g "$1")" == "$PUID:$PGID" ]] || sudo chown -R "$PUID:$PGID" "$1"; }
sudo chown "$PUID:$PGID" "$CONFIG_ROOT"
while IFS= read -r -d '' d; do own "$d"; done \
  < <(find "$CONFIG_ROOT" -mindepth 1 -maxdepth 1 ! -name immich-db -print0)
own "$DATA_ROOT"
own "$PHOTOS_ROOT"
# Sub-trees can be wrong even when the top folder is right (e.g. created by root earlier).
for d in "$DATA_ROOT"/usenet "$DATA_ROOT"/media; do own "$d"; done

# ---------------------------------------------------------------- GPU for Jellyfin
GPU="$(envget GPU)"; GPU="${GPU:-auto}"
if [[ "$GPU" == auto ]]; then
  if lspci | grep -iE 'vga|3d|display' | grep -qi nvidia; then GPU=nvidia
  elif [[ -d /dev/dri ]]; then GPU=dri
  else GPU=none; fi
fi
log "GPU mode: $GPU"
COMPOSE_FILES=docker-compose.yml
case "$GPU" in
  dri)
    if [[ -d /dev/dri ]]; then COMPOSE_FILES+=":docker-compose.gpu-dri.yml"
    else warn "GPU=dri but /dev/dri doesn't exist (no driver loaded?); GPU disabled."; fi ;;
  nvidia)
    if ! command -v nvidia-smi >/dev/null 2>&1 || ! nvidia-smi >/dev/null 2>&1; then
      warn "NVIDIA GPU found but the driver isn't working. Install it first (RPM Fusion:"
      warn "  sudo dnf install akmod-nvidia xorg-x11-drv-nvidia-cuda, then reboot). GPU disabled."
    else
      if ! command -v nvidia-ctk >/dev/null 2>&1; then
        curl -fsSL https://nvidia.github.io/libnvidia-container/stable/rpm/nvidia-container-toolkit.repo \
          | sudo tee /etc/yum.repos.d/nvidia-container-toolkit.repo >/dev/null
        sudo dnf -y install nvidia-container-toolkit
      fi
      if ! grep -qs nvidia /etc/docker/daemon.json; then
        sudo nvidia-ctk runtime configure --runtime=docker
        log "Restarting Docker to load the NVIDIA runtime (containers restart automatically)"
        sudo systemctl restart docker
      fi
      COMPOSE_FILES+=":docker-compose.gpu-nvidia.yml"
    fi ;;
  none) ;;
  *) warn "Unknown GPU='$GPU' (use auto, dri, nvidia or none); GPU disabled." ;;
esac
env_set COMPOSE_FILE "$COMPOSE_FILES"

# ---------------------------------------------------------------- firewall
log "Configuring firewalld"
sudo systemctl enable --now firewalld
open_port() { sudo firewall-cmd --permanent --add-port="$1/tcp" >/dev/null; }
if [[ "$(envget IMMICH_BIND_IP)" != "127.0.0.1" ]]; then open_port 2283; fi    # Immich phone app
if [[ "$(envget JELLYFIN_BIND_IP)" != "127.0.0.1" ]]; then open_port 8096; fi  # Jellyfin TVs
sudo firewall-cmd --reload >/dev/null
# The other apps are bound to 127.0.0.1 by BIND_IP, so they aren't reachable from the LAN.

# ---------------------------------------------------------------- apply
log "Done with host setup"
if [[ "${FILL_ENV:-0}" == 1 ]]; then
  echo "1. Edit .env (VPN keys, Cloudflare token, Immich + backup credentials)."
  echo "2. Re-run ./init.sh to create folders and start the stack."
  exit 0
fi
if [[ "${NEED_RELOGIN:-0}" == 1 ]]; then
  echo "You were added to the 'docker' group. Log out and back in, then re-run ./init.sh."
  exit 0
fi

log "Applying the stack (docker compose up -d)"
docker compose pull --quiet --ignore-pull-failures || true
docker compose up -d --remove-orphans
docker compose ps
echo
echo "Jellyfin on the LAN: http://$(hostname -I | awk '{print $1}'):8096"
if [[ "$COMPOSE_FILES" == *gpu* ]]; then
  echo "Enable the GPU in Jellyfin: Dashboard -> Playback -> Transcoding (VAAPI/QSV or NVENC)."
fi
