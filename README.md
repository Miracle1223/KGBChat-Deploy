# KGBChat (Mattermost) — Fresh Server Deployment Guide

This guide walks through deploying the portable KGBChat/Mattermost bundle onto a
**brand-new Linux server** — from a bare OS install to a running, TLS-enabled
chat server with working calls.

Everything the server needs is inside `bundle/mattermost-portable/`:

| Component | What | Where in bundle |
|---|---|---|
| Mattermost server + `mmctl` | custom build v11.11.0 (no artificial limits) | `mattermost/bin/` |
| Web client (rebranded) | pre-built | `mattermost/client/` |
| Caddy | static binary, HTTPS reverse proxy (self-signed certs) | `caddy/` |
| `mmserver` | start/stop/status control script | bundle root |
| `mm-maintenance` | scheduled DB backup + old-file cleanup | bundle root |
| `mmserver.env` | persistent host/URL overrides | bundle root |
| `calls-config.json` | calls plugin settings template | bundle root |

**External requirements installed on the server: Docker + curl.** PostgreSQL
runs as a Docker container; nothing else is installed system-wide. Caddy is
bundled — you do **not** need to install it separately.

---

## Architecture

```
                    ┌────────────────────── server ──────────────────────┐
 users ── HTTPS ───►│ Caddy :8443 ── reverse_proxy ──► Mattermost :8065  │
        (browser/   │   (bundle caddy/, self-signed)        │            │
         desktop)   │                                       ▼            │
 users ── UDP/TCP ─►│ Calls media :8445 (plugin, built into server)      │
        :8445       │                                       │            │
                    │                     PostgreSQL 14 (Docker,         │
                    │                     127.0.0.1:5432, volume         │
                    │                     mm-postgres-data)              │
                    └────────────────────────────────────────────────────┘
```

- Mattermost listens on plain HTTP `:8065` (localhost use / behind proxy).
- Caddy terminates TLS on `:8443` and proxies to `:8065`. TLS is **required**
  for calls/screensharing (WebRTC needs a secure context).
- Calls media flows directly on `:8445` UDP (fallback TCP `:8445`) —
  **not** through Caddy.
- Postgres is bound to `127.0.0.1` only — never exposed to the network.

---

## 1. Server prerequisites

- 64-bit Linux (x86_64). Tested on Ubuntu 22.04/24.04; any systemd distro works.
- 2+ CPU cores, 4 GB+ RAM, 20 GB+ disk for the application, plus storage for
  uploaded files (currently about 54 GB; allow at least 100 GB free when
  restoring this deployment).
- A static LAN IP or DNS name that clients will use (referred to as
  `PUBLIC_HOST` below).
- A non-root user with sudo (examples assume user `mm`).

Update the OS first:

```bash
sudo apt update && sudo apt upgrade -y
sudo apt install -y curl ca-certificates gnupg rsync
```

## 2. Install Docker

Official Docker Engine (Ubuntu/Debian):

```bash
# Add Docker's official GPG key and repository
sudo install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/ubuntu/gpg | \
    sudo gpg --dearmor -o /etc/apt/keyrings/docker.gpg
echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] \
    https://download.docker.com/linux/ubuntu $(. /etc/os-release && echo $VERSION_CODENAME) stable" | \
    sudo tee /etc/apt/sources.list.d/docker.list > /dev/null
sudo apt update
sudo apt install -y docker-ce docker-ce-cli containerd.io

# Let the deploy user run docker without sudo (log out/in afterwards!)
sudo usermod -aG docker "$USER"

# Docker must come back after reboot
sudo systemctl enable --now docker
```

Verify (in a **new** shell so the group change applies):

```bash
docker run --rm hello-world
```

> **Air-gapped server?** Also pre-pull the database image on a connected
> machine and transfer it:
> `docker pull postgres:14 && docker save postgres:14 | gzip > postgres14.tar.gz`
> then on the server: `gunzip -c postgres14.tar.gz | docker load`.

## 3. Firewall

Open only what clients need. With `ufw`:

```bash
sudo ufw allow OpenSSH
sudo ufw allow 8443/tcp    # HTTPS (Caddy → Mattermost)
sudo ufw allow 8445/tcp    # Calls media fallback
sudo ufw allow 8445/udp    # Calls media (primary)
# Optional: plain-HTTP legacy port, only if you keep EXTRA_ORIGINS on it
# sudo ufw allow 8065/tcp
sudo ufw enable
```

Do **not** open `5432` (Postgres) or `2019` (Caddy admin) — they are
localhost-only by design.

> If the server sits behind NAT / a hypervisor (e.g. VirtualBox), forward the
> same ports: TCP `8443`, TCP+UDP `8445` (and optionally TCP `8065`).

## 4. Transfer the bundle

On the **build machine** (this repo), produce a fresh release and bundle first
if needed (`./deploy.sh --rebuild` builds + deploys into
`bundle/mattermost-portable/` locally). Then ship the bundle:

```bash
# On the build machine — exclude local runtime state
cd ~/Mattermost/deploy/bundle
tar --exclude='mattermost-portable/mattermost/logs' \
    --exclude='mattermost-portable/run' \
    --exclude='mattermost-portable/caddy/data' \
    --exclude='mattermost-portable/caddy/config' \
    -czf mattermost-portable-linux-amd64.tar.gz mattermost-portable
scp mattermost-portable-linux-amd64.tar.gz mm@SERVER_IP:~
```

On the **server**:

```bash
cd ~
tar xzf mattermost-portable-linux-amd64.tar.gz
cd mattermost-portable
```

> **Migrating existing data?** Also copy `mattermost/data/` (file uploads) and
> a database dump — see [§10 Backup & restore](#10-backup--restore).

## 5. Configure

All deployment-specific settings live in `mmserver.env` (sourced by `mmserver`
on every start). Edit it for the new server:

```bash
# mmserver.env
PUBLIC_HOST=192.168.1.50                     # IP/hostname clients type
SITE_URL=https://192.168.1.50:8443           # full URL clients use
# EXTRA_ORIGINS="http://192.168.1.50:8065"   # optional extra allowed origins

# CHANGE BEFORE FIRST START — baked into the DB container on creation:
PG_PASSWORD=choose-a-strong-password
```

Key variables understood by `mmserver` (env or `mmserver.env`):

| Variable | Default | Purpose |
|---|---|---|
| `PUBLIC_HOST` | `SITE_HOST` | external IP/hostname; used for the TLS cert SAN and default-SNI |
| `SITE_URL` | `https://PUBLIC_HOST:8443` (TLS) | the exact URL users type — must match, or WebSockets fail |
| `HTTPS_PORT` / `HTTP_PORT` | `8443` / `8080` | Caddy listen ports |
| `MM_PORT` | `8065` | Mattermost internal HTTP port |
| `EXTRA_ORIGINS` | — | extra allowed CORS/WebSocket origins (space-separated URLs) |
| `PG_PORT` / `PG_USER` / `PG_PASSWORD` / `PG_DB` | `5432` / `mmuser` / `mmuser_password` / `mattermost` | PostgreSQL settings |

⚠️ `PG_PASSWORD` is written into the Postgres container **on first creation**.
Changing it later requires recreating the container (or `ALTER USER` inside it)
— set it right before the first start and keep the same value afterwards.
Restrict `mmserver.env` to its owner (`chmod 600 mmserver.env`); it may contain
the database password and deployment addresses.

Two operating modes:

- **TLS mode (default, required for calls):** active automatically because
  `caddy/caddy` exists. Caddy serves `https://PUBLIC_HOST:8443` with a
  self-signed certificate (`local_certs`).
- **Plain-HTTP mode:** delete/rename the `caddy/` directory and set
  `SITE_URL=http://HOST:8065`. Calls will **not** work (no secure context).
  Only for throwaway LAN tests.

### Update the Caddyfile host list

`caddy/Caddyfile` pins the addresses Caddy will answer TLS for. On a new
server, replace the old IP (`172.16.33.19` / `172-16-33-19.nip.io`) with your
`PUBLIC_HOST` in **both** the global options (`default_sni`, `fallback_sni`
defaults) and the site address line, e.g.:

```
192.168.1.50:{$HTTPS_PORT:8443}, localhost:{$HTTPS_PORT:8443}, 127.0.0.1:{$HTTPS_PORT:8443} {
```

Then clear the cert cache carried over from the old machine so certificates are
re-issued with the new SAN:

```bash
rm -rf caddy/data caddy/config
```

> **Real domain + trusted certificate?** If the server has a public DNS name,
> remove `local_certs` / `skip_install_trust` from the Caddyfile, use the
> domain as the site address, and open port 80/443 — Caddy will obtain a
> Let's Encrypt certificate automatically. Otherwise clients must accept the
> self-signed cert once (or you distribute `caddy/data/.../root.crt` as a
> trusted CA).

### Update calls-config.json

Set `icehostoverride` to the new `PUBLIC_HOST` (the address clients reach for
media). Ports stay `8445` (do **not** use `8443` — it clashes with Caddy).

## 6. First start

```bash
./mmserver start
```

What happens, in order:

1. **PostgreSQL** — creates container `mm-postgres` (image `postgres:14`,
   volume `mm-postgres-data`, restart policy `unless-stopped`) and waits until
   ready.
2. **Mattermost** — started with config injected via `MM_*` environment
   variables (SiteURL, CORS origins, DB datasource, telemetry/marketplace/
   push-notifications disabled, local mode enabled). Logs go to
   `mattermost/logs/mattermost.out`.
3. **Caddy** — HTTPS on `:8443` (TLS mode only).

Check:

```bash
./mmserver status
# mattermost : running (pid …)
# caddy      : running
# postgres   : running
# endpoint   : https://… — OK
```

Open `https://PUBLIC_HOST:8443` in a browser, accept the self-signed
certificate, and **create the first account — it becomes the system admin**.

### Control commands

```bash
./mmserver start | stop | restart | status | logs
```

## 7. Calls plugin

The calls plugin binary is installed via `mmctl` (local mode is already
enabled by `mmserver`). With the plugin tarball (e.g.
`calls-v1.11.6-kgb.tar.gz` — the patched build with incoming-call desktop
events) on the server:

```bash
cd ~/mattermost-portable
./mattermost/bin/mmctl --local plugin add --force /path/to/calls-v1.11.6-kgb.tar.gz
./mattermost/bin/mmctl --local config patch calls-config.json
./mattermost/bin/mmctl --local plugin enable com.mattermost.calls
```

Notes:

- Plugin **v1.11.x** is required — v1.12+ needs server ≥ 12.
- Group calls on an unlicensed server are enabled by
  `MM_CALLS_GROUP_CALLS_ALLOWED=true`, which `mmserver` already exports.
- Clients **must** use the `https://` URL — WebRTC refuses to run on plain
  HTTP.
- Verify media connectivity: start a call, then
  `sudo ss -ulnp | grep 8445` should show the plugin listening.

## 8. Start on boot

Option A — user cron (matches the current dev setup):

```bash
crontab -e
# add:
@reboot /home/mm/mattermost-portable/mmserver start >> /home/mm/mattermost-portable/mattermost/logs/autostart.log 2>&1
```

Option B — systemd unit (cleaner on a dedicated server):

```bash
sudo tee /etc/systemd/system/mmserver.service > /dev/null <<'EOF'
[Unit]
Description=KGBChat (Mattermost portable bundle)
After=network-online.target docker.service
Requires=docker.service

[Service]
Type=forking
User=mm
ExecStart=/home/mm/mattermost-portable/mmserver start
ExecStop=/home/mm/mattermost-portable/mmserver stop
RemainAfterExit=yes
TimeoutStartSec=180

[Install]
WantedBy=multi-user.target
EOF
sudo systemctl daemon-reload
sudo systemctl enable --now mmserver
```

(The Postgres container also auto-restarts with Docker thanks to its
`unless-stopped` policy, so `mmserver start` finds it already running.)

## 9. Updating the server

From the build machine, `./deploy.sh` (in this `deploy/` folder) builds a
release tarball into `releases/` and deploys it into the **local** bundle. For
a remote server, ship the new release and sync only the code directories —
**never** overwrite `config/`, `data/`, or `logs/`:

```bash
# On the build machine
./deploy.sh --rebuild            # answer "n" to local deploy questions as needed
scp releases/mattermost-YYYYMMDD-HHMMSS.tar.gz mm@SERVER_IP:~

# On the server
cd ~/mattermost-portable
./mmserver stop
tar xzf ~/mattermost-YYYYMMDD-HHMMSS.tar.gz -C /tmp
for d in bin client i18n fonts templates prepackaged_plugins; do
    rm -rf "mattermost/$d" && cp -a "/tmp/mattermost/$d" "mattermost/$d"
done
rm -rf /tmp/mattermost
./mmserver start
curl -k https://localhost:8443/api/v4/system/ping   # expect "status":"OK"
```

Database schema migrations run automatically on first start of a newer build.
**Take a backup before updating** (next section).

### Dev/test server (build machine only)

`./devserver.sh start|stop|restart|status|logs|backup` runs a second Mattermost
instance **built from the source tree** on `http://localhost:8067`, sharing the
**live production database and data directory** (deliberate choice — test code
against real data). Guardrails: an automatic `pg_dump` before every start
(`bundle/backups/devstart-*.sql.gz`, keeps 5), plugins disabled (prod calls
plugin owns port 8445), job server disabled, site name shows "KGBChat DEV".
Local mode: `MMCTL_LOCAL_SOCKET_PATH=/tmp/mattermost_dev_local.socket mmctl --local ...`

⚠️ Any **new DB migration** in the source tree is applied to the live DB the
moment the dev server starts — restore from the devstart backup if that was
unintended. Real users see dev-created posts/status changes immediately.

## 10. Backup & restore

The portable deployment's restorable state is:

| What | Where | Backup command |
|---|---|---|
| Database | PostgreSQL database `mattermost` in Docker volume `mm-postgres-data` | logical `pg_dump`, below |
| Server, config, Caddy, and calls plugin | `mattermost-portable/` except uploads and runtime files | bundle archive, below |
| Uploaded files | `mattermost/data/` (about 54 GB currently) | transfer separately; not in the archive |

Keep backups outside the bundle, with private permissions. Both the database
dump and bundle contain sensitive content; do not commit them to Git or send
them over an untrusted connection.

Database dump (PostgreSQL and Mattermost can stay running):

```bash
umask 077
set -o pipefail
docker exec mm-postgres pg_dump -U mmuser mattermost \
  | gzip -1 > /secure/backup/path/mm-db-$(date +%Y%m%d-%H%M%S).sql.gz
gzip -t /secure/backup/path/mm-db-YYYYMMDD-HHMMSS.sql.gz
```

Bundle archive (run from the bundle root; uploaded files are intentionally
excluded and must be transferred separately):

```bash
umask 077
tar --use-compress-program='pigz -1' \
  --exclude=./backups --exclude=./run --exclude=./mattermost/logs \
  --exclude=./mattermost/data \
  -cf /secure/backup/path/mattermost-portable.tar.gz .
```

`pigz` is optional and speeds up compression; if it is unavailable, use
`tar -czf /secure/backup/path/mattermost-portable.tar.gz` with the same excludes.
Transfer `mattermost/data/` separately to the matching path in the restored
bundle; do not start Mattermost until that transfer is complete.

Copy both files off the source server and record their SHA-256 checksums. The
database dump is a transaction-consistent database snapshot; the live file
archive or separate upload-file transfer is not atomic with it. For the final
cutover, stop writes and finish both the database dump and upload transfer
during the same maintenance window.

Restore onto a new host:

1. Install Docker and `curl`, copy the archive and SQL dump over a trusted
   channel, and verify checksums before extraction.
2. Extract the bundle as the account that will run it. Set `PUBLIC_HOST`,
   `SITE_URL`, `PG_PASSWORD`, and any required `EXTRA_ORIGINS` in
   `mmserver.env`; update the host list in `caddy/Caddyfile` and
   `icehostoverride` in `calls-config.json`. Restrict `mmserver.env` to its
   owner. Do not expose the new service before restore is complete.
3. Start once to create the PostgreSQL container, then stop the stack and start
   only PostgreSQL:

   ```bash
   ./mmserver start
   ./mmserver stop
   docker start mm-postgres
   ```

4. On this new, empty Docker volume only, recreate the app database and import
   the dump:

   ```bash
   docker exec mm-postgres dropdb -U mmuser -d postgres --if-exists mattermost
   docker exec mm-postgres createdb -U mmuser -d postgres -O mmuser mattermost
   set -o pipefail
   gzip -dc /path/to/mm-db-YYYYMMDD-HHMMSS.sql.gz |
     docker exec -i mm-postgres psql -v ON_ERROR_STOP=1 -U mmuser -d mattermost
   ```

5. Start and verify the restored deployment:

   ```bash
   ./mmserver start
   ./mmserver status
   curl -kfsS https://localhost:8443/api/v4/system/ping
   ```

The bundle archive does not contain `mattermost/data/`; transfer it separately
or old file attachments will 404. The SQL dump does not contain PostgreSQL roles
or passwords; the new container creates the configured `mmuser`. Do not run
the database drop command against the source server. For the complete
destination-specific checklist and checksums for the 2026-12-14 backup, see
`documents/restore-server.md` in the documents repository.

### Scheduled maintenance (cron)

The bundle ships `mm-maintenance` with two subcommands:

```bash
./mm-maintenance backup-db       # pg_dump → backups/db-YYYYMMDD-HHMMSS.sql.gz, keeps last 8
./mm-maintenance cleanup-files   # delete uploads > 100 MB AND older than 180 days
```

Tunables (env or `mmserver.env`): `KEEP_BACKUPS=8`, `MAX_SIZE_MB=100`,
`MAX_AGE_DAYS=180`. Both log to `mattermost/logs/maintenance.log`.

Schedule them on the server (Monday morning):

```bash
crontab -e
# add (adjust the path):
0 3 * * 1  /home/mm/mattermost-portable/mm-maintenance backup-db      >> /home/mm/mattermost-portable/mattermost/logs/maintenance.log 2>&1
30 3 * * 1 /home/mm/mattermost-portable/mm-maintenance cleanup-files  >> /home/mm/mattermost-portable/mattermost/logs/maintenance.log 2>&1
```

Notes:

- `backup-db` runs against the live database (no downtime) and requires the
  `mm-postgres` container to be running.
- `cleanup-files` only touches the date-named upload folders inside
  `mattermost/data/` (e.g. `20260924/…`) — avatars, team icons and branding
  are never deleted. Deleted attachments remain referenced in old posts and
  will show a download error there; that is expected.
- Backups land in `backups/` inside the bundle — copy them off the server
  regularly if the data matters.

## 11. Troubleshooting

| Symptom | Cause / fix |
|---|---|
| Browser can't reach `https://IP:8443` at all | Firewall/NAT: TCP 8443 not open/forwarded. Also check `./mmserver status` shows caddy running. |
| TLS handshake fails / wrong certificate | `PUBLIC_HOST` missing from the Caddyfile site list or `default_sni`/`fallback_sni`. Fix Caddyfile, `rm -rf caddy/data caddy/config`, restart. |
| Logged in but no realtime updates; WebSocket 403/1006 in devtools | The URL in the browser isn't in the allowed origins. It must equal `SITE_URL` or be listed in `EXTRA_ORIGINS`. Restart after changing. |
| Calls connect but no audio/video | UDP 8445 blocked/not forwarded, or `icehostoverride` in the calls config still points at the old IP. |
| Calls button missing / "not enabled" | Plugin not enabled, or the channel not enabled for calls (`defaultenabled=true` in calls config), or client is on plain HTTP. |
| `docker: permission denied` | User not in the `docker` group, or you didn't re-login after `usermod -aG docker`. |
| Postgres auth failures after changing `PG_PASSWORD` | Password only applies on container creation. Either recreate (`docker rm -f mm-postgres && docker volume rm mm-postgres-data` — **destroys data**) or `docker exec mm-postgres psql -U mmuser -c "ALTER USER mmuser PASSWORD 'new';"`. |
| Mattermost exits during startup | `./mmserver logs` (or `mattermost/logs/mattermost.out`) — usually DB connectivity or a port already in use. |
| Ports 8443/8445 already in use | Another service owns them: `sudo ss -tlnp \| grep -E '8443\|8445'`. Change `HTTPS_PORT` / calls ports accordingly. |

Useful commands:

```bash
./mmserver logs                              # follow server log
docker logs mm-postgres --tail 50            # database log
curl -k https://localhost:8443/api/v4/system/ping
./mattermost/bin/mmctl --local user list     # CLI administration
```

---

## Appendix: files in this deploy/ folder

| Path | Purpose |
|---|---|
| `deploy.sh` | build-machine pipeline: build server → tarball in `releases/` → deploy into local bundle → health check (`--rebuild` / `--no-rebuild`) |
| `releases/` | versioned release tarballs (last 5 kept) |
| `bundle/mattermost-portable/` | the deployable bundle described above |
| `bundle/mattermost-portable/README.md` | short in-bundle quick-start (subset of this guide) |
