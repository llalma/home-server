# Home server

Docker Compose stack for Fedora Server: Usenet + *arr behind a Windscribe VPN, Jellyfin, Immich with offsite photo-only backup, all exposed through a Cloudflare Tunnel.

| Service | Purpose | Port | Network |
|---|---|---|---|
| gluetun | Windscribe VPN + kill switch | n/a | host |
| sabnzbd | Usenet downloader | 8080 | VPN |
| prowlarr | Indexer manager | 9696 | VPN |
| sonarr / radarr | TV / movies | 8989 / 7878 | VPN |
| bazarr | Subtitles | 6767 | VPN |
| jellyfin | Media player (GPU transcoding) | 8096 (LAN + tunnel) | direct |
| seerr | Requests UI | 5055 | direct |
| immich | Photos | 2283 (LAN + tunnel) | direct |
| photo-backup | restic to B2/S3, photos only | n/a | direct |
| cloudflared | Tunnel | n/a | direct |

## Setup

1. Run `./init.sh`. It installs Docker (falling back to Fedora's `moby-engine`), loads `tun`, sets SELinux for GPU devices, creates `.env`, creates the data folders, detects your GPU, opens the LAN ports in firewalld and finally runs `docker compose up -d`.
2. First run only: it stops after creating `.env`. Fill it in and run `./init.sh` again. Log out and back in if it says you were added to the `docker` group.
3. **Re-running is safe on a live server.** It never overwrites values you set in `.env`, adds any new settings with defaults, skips re-owning folders that are already right, leaves `immich-db` alone, and re-applies the stack. Use it after every `git pull`.
4. Check the VPN: `docker exec sabnzbd wget -qO- https://ifconfig.me` should show a Windscribe IP, not yours.

`init.sh` warns if a value in `.env` contains a single `$` (Compose would cut it short; write `$$`).

## Jellyfin on the TV and GPU transcoding

Jellyfin listens on the LAN (`JELLYFIN_BIND_IP=0.0.0.0`), so TVs connect directly to `http://<server-lan-ip>:8096` without Cloudflare. Enter the address by hand, since auto-discovery doesn't cross Docker's port mapping. Give the server a fixed IP (router DHCP reservation). Set `JELLYFIN_BIND_IP=127.0.0.1` to turn this off.

`GPU=auto` in `.env` makes `init.sh` pick the override file: `docker-compose.gpu-dri.yml` for Intel/AMD, `docker-compose.gpu-nvidia.yml` for NVIDIA (it installs `nvidia-container-toolkit`, but the NVIDIA driver must already work, so `nvidia-smi` has to succeed). Force it with `GPU=dri|nvidia|none`. The result goes in `COMPOSE_FILE`, which `docker compose` reads from `.env`, so plain `docker compose up -d` keeps working. Then switch it on in Jellyfin: Dashboard -> Playback -> Transcoding (VAAPI or QSV for Intel/AMD, NVENC for NVIDIA).

SELinux stays enforcing. The `:z` labels on the volumes handle it.

## Cloudflare Tunnel

Create a tunnel in Zero Trust and put its token in `.env`. Add public hostnames in the dashboard. Everything is addressed by container name on the Docker network, except the VPN-routed apps, which live inside `gluetun`:

| Hostname | Service URL |
|---|---|
| photos.example.com | `http://immich-server:2283` |
| watch.example.com | `http://jellyfin:8096` |
| request.example.com | `http://seerr:5055` |
| sonarr.example.com | `http://gluetun:8989` |
| radarr.example.com | `http://gluetun:7878` |
| prowlarr.example.com | `http://gluetun:9696` |
| sab.example.com | `http://gluetun:8080` |
| bazarr.example.com | `http://gluetun:6767` |

### Lock everything behind Cloudflare Access

Every hostname gets a Cloudflare Access application (Zero Trust -> Access -> Applications, free for up to 50 users), so nobody reaches a login page without passing Cloudflare first.

1. **Humans (browser):** on each application add an **Allow** policy for your email(s) with One-time PIN login.
2. **Phone apps:** create a service token (Access -> Service Auth -> Create Service Token) and copy the Client ID and Secret. On the apps that must work from a phone (photos, watch), add a second policy with action **Service Auth** that includes that token.
3. In the Immich app, set Settings -> Advanced -> Custom proxy headers: `CF-Access-Client-Id` and `CF-Access-Client-Secret`. (Check the exact menu name in your app version.)
4. Jellyfin's native apps generally can't send custom headers. Either use Jellyfin in a browser (works with the email login), or add a **Bypass** policy limited to your home IP for `watch.example.com`, or reach Jellyfin over the LAN or Tailscale.
5. Turn off public signups in Immich and use a strong admin password.

| Hostname | Access policy |
|---|---|
| photos | Allow your email + Service Auth token |
| watch | Allow your email (+ token or home-IP bypass for native apps) |
| request, sonarr, radarr, prowlarr, sab, bazarr | Allow your email only |

### Immich phone upload

Install the Immich app, log in at `https://photos.example.com`, choose the albums to back up and enable automatic and background backup. For large videos set the app's local network URL to `http://<server-lan-ip>:2283`, which is used on home Wi-Fi and avoids Cloudflare's upload cap. Open the port once:

```
sudo firewall-cmd --add-port=2283/tcp --permanent && sudo firewall-cmd --reload
```

Set `IMMICH_BIND_IP=127.0.0.1` in `.env` if you don't want the LAN URL. Android: exclude Immich from battery optimisation. iOS: leave Background App Refresh on.

Limits to know about:
- Free Cloudflare plans cap uploads at 100 MB per request. Large videos can fail through the tunnel. Use the LAN URL above (or Tailscale) for those.
- Cloudflare's terms restrict serving video through the proxy. Streaming Jellyfin through the tunnel for yourself is common but technically a gray area. Use Tailscale for Jellyfin if you want to be safe.
- SABnzbd rejects unknown hostnames. Add `sab.example.com` to `host_whitelist` in Config -> Special.

## Wiring the apps (first run)

Because the VPN apps share one network namespace, they talk to each other on `localhost`:
- SABnzbd: add your Usenet provider. Set the folders to `/data/usenet/incomplete` and `/data/usenet/complete`. Use categories `tv` and `movies`.
- Prowlarr: add your Usenet indexers. Add Sonarr (`http://localhost:8989`) and Radarr (`http://localhost:7878`) as apps.
- Sonarr/Radarr: download client SABnzbd at `localhost:8080`. Root folders are `/data/media/tv` and `/data/media/movies`.
- Seerr and Jellyfin are outside the VPN, so use `http://gluetun:8989` and `http://gluetun:7878` to reach Sonarr and Radarr.
- Always use `/data/...` paths in every app. That keeps imports as hardlinks.

## Recyclarr and API keys

`./init.sh` generates fixed API keys for Prowlarr, Sonarr and Radarr into `.env`. The containers read them as `*__AUTH__APIKEY`, so the keys are the same on every start. Use them when linking apps in the UI. `recyclarr` (v9, runs as a server and needs `RECYCLARR_API_KEY`, also generated by `init.sh`) syncs TRaSH Guides quality profiles from `recyclarr/recyclarr.yml` daily at midnight. The file follows the official templates at https://github.com/recyclarr/config-templates. Copy extra custom-format groups from there if you want them. Dry-run with `docker compose exec recyclarr recyclarr sync --preview`. Prowlarr indexers, app links and download clients still need the one-time UI setup above.

## Photo backup

Three containers share one restic repo: `photo-backup` runs nightly at 03:30 against `PHOTOS_ROOT` (originals plus Immich's automatic daily DB dump in `backups/`). It skips `thumbs/` and `encoded-video/`, which Immich can regenerate. Data is encrypted client-side, deduplicated, and `photo-backup-prune` thins old snapshots weekly (7 daily, 5 weekly, 12 monthly, 3 yearly). `photo-backup-check` verifies a sample monthly.

Uses Backblaze B2: create a bucket and an application key restricted to that bucket, then fill `RESTIC_REPOSITORY=b2:<bucket>:immich`, `B2_ACCOUNT_ID` and `B2_ACCOUNT_KEY` in `.env`.

The backup container initialises the repo itself on first start, so no manual `restic init` is needed.
```
docker compose exec photo-backup restic snapshots
```
Test a restore before you trust it: `docker compose exec photo-backup restic restore latest --target /tmp/restore --include /data/backups`.

Nothing else is backed up. If you want app settings (Sonarr, etc.) kept too, add `CONFIG_ROOT` as another restic source. Back up `.env` or at least `RESTIC_PASSWORD` somewhere off the server.

## Privacy note

The VPN hides your downloads from your ISP. It doesn't hide you from your Usenet provider or indexers, so don't reuse an identifiable email there. Immich and Jellyfin go through Cloudflare, not the VPN. That's intentional, because tunnelling them through Windscribe would break remote access and gain nothing.
