# Home server

Docker Compose stack for Fedora Server: Usenet + *arr behind a Windscribe VPN, Jellyfin, Immich with offsite photo-only backup, all exposed through a Cloudflare Tunnel.

| Service | Purpose | Port | Network |
|---|---|---|---|
| gluetun | Windscribe VPN + kill switch | n/a | host |
| sabnzbd | Usenet downloader | 8080 | VPN |
| prowlarr | Indexer manager | 9696 | VPN |
| sonarr / radarr | TV / movies | 8989 / 7878 | VPN |
| bazarr | Subtitles | 6767 | VPN |
| jellyfin | Media player | 8096 | direct |
| seerr | Requests UI | 5055 | direct |
| immich | Photos | 2283 (LAN + tunnel) | direct |
| photo-backup | restic to B2/S3, photos only | n/a | direct |
| cloudflared | Tunnel | n/a | direct |

## Setup

1. Run `./init.sh`. On a blank Fedora Server it installs Docker (falling back to Fedora's `moby-engine` if Docker's repo doesn't support your release yet), loads the `tun` module, enables firewalld and opens the Immich LAN port. It also creates `.env`, and it creates the data folders from the paths in `.env`.
2. Fill in `.env`, then run `./init.sh` again so the folders are created at your chosen paths. Log out and back in if the script says you were added to the `docker` group.
3. `docker compose up -d`, then `docker compose logs -f gluetun` and confirm it connects.
4. Check the VPN: `docker exec sabnzbd wget -qO- https://ifconfig.me` should show a Windscribe IP, not yours.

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

`./init.sh` generates fixed API keys for Prowlarr, Sonarr and Radarr into `.env`. The containers read them as `*__AUTH__APIKEY`, so the keys are the same on every start. Use them when linking apps in the UI. `recyclarr` syncs TRaSH Guides quality profiles from `recyclarr/recyclarr.yml` daily. The template names in that file are from memory and may have changed. Run `docker compose exec recyclarr recyclarr list templates` to check, and `recyclarr sync --preview` to dry-run. Prowlarr indexers, app links and download clients still need the one-time UI setup above.

## Photo backup

`photo-backup` runs restic nightly at 03:30 against `PHOTOS_ROOT` (originals plus Immich's automatic daily DB dump in `backups/`). It skips `thumbs/` and `encoded-video/`, which Immich can regenerate. Data is encrypted client-side, deduplicated, and pruned (7 daily, 5 weekly, 12 monthly, 3 yearly).

Uses Backblaze B2: create a bucket and an application key restricted to that bucket, then fill `RESTIC_REPOSITORY=b2:<bucket>:immich`, `B2_ACCOUNT_ID` and `B2_ACCOUNT_KEY` in `.env`.

First run: initialise the repo once.
```
docker compose exec photo-backup restic init
docker compose exec photo-backup restic snapshots
```
Test a restore before you trust it: `docker compose exec photo-backup restic restore latest --target /tmp/restore --include /data/backups`.

Nothing else is backed up. If you want app settings (Sonarr, etc.) kept too, add `CONFIG_ROOT` as another restic source. Back up `.env` or at least `RESTIC_PASSWORD` somewhere off the server.

## Privacy note

The VPN hides your downloads from your ISP. It doesn't hide you from your Usenet provider or indexers, so don't reuse an identifiable email there. Immich and Jellyfin go through Cloudflare, not the VPN. That's intentional, because tunnelling them through Windscribe would break remote access and gain nothing.
