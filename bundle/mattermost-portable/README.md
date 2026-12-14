# Mattermost Portable Server

Self-contained Mattermost deployment (custom build, no artificial limits) that
runs on any 64-bit Linux laptop. Includes:

| Component | What | Where |
|---|---|---|
| Mattermost server + mmctl | custom build v11.11.0 (team edition) | `mattermost/` |
| Web client | pre-built | `mattermost/client/` |
| `mmserver` | start/stop control script | bundle root |

**Only external requirement: Docker** (used to run PostgreSQL).
`curl` must also be available (present on virtually every distro).

## Quick start

```bash
tar xzf mattermost-portable-linux-amd64.tar.gz
cd mattermost-portable
./mmserver start
```

Then open **http://localhost:8065** and create the first account (it becomes
the system admin).

## Commands

```bash
./mmserver start     # start postgres → mattermost
./mmserver stop      # stop everything (reverse order)
./mmserver restart
./mmserver status    # per-component state + endpoint health check
./mmserver logs      # follow the server log
```

## Maintenance

```bash
./mm-maintenance backup-db       # pg_dump → backups/ (keeps last 8)
./mm-maintenance cleanup-files   # delete uploads > 100 MB and older than 180 days
```

Tunables via env / `mmserver.env`: `KEEP_BACKUPS`, `MAX_SIZE_MB`,
`MAX_AGE_DAYS`. Logs: `mattermost/logs/maintenance.log`. Suggested cron:
Monday 03:00 backup, 03:30 cleanup (see `deploy/README.md`).

## Configuration

Override defaults with environment variables when starting:

```bash
MM_PORT=8000 SITE_HOST=192.168.1.50 ./mmserver start
```

| Variable | Default | Purpose |
|---|---|---|
| `SITE_HOST` | `localhost` | hostname/IP clients connect to |
| `MM_PORT` | `8065` | Mattermost HTTP port |
| `PG_PORT` / `PG_USER` / `PG_PASSWORD` / `PG_DB` | `5432` / `mmuser` / `mmuser_password` / `mattermost` | PostgreSQL settings |

**Change `PG_PASSWORD` before first start** — it is baked into the database
container on creation. Use the same values on every subsequent start.

Further server settings: edit `mattermost/config/config.json` (or use the
System Console) — but note the script overrides `SiteURL`, `ListenAddress`,
and `SqlSettings` via environment variables, so change those via the table
above instead.

> Note: this setup serves plain HTTP. That's fine on a private VM/LAN.
> If you ever expose it to the internet, put a TLS reverse proxy
> (e.g. Caddy or nginx) in front.

## Data locations

| Data | Location |
|---|---|
| Database | Docker volume `mm-postgres-data` |
| Uploaded files | `mattermost/data/` |
| Server logs | `mattermost/logs/` |

For a complete migration backup, keep two separate artifacts:

1. A logical database dump from `./mm-maintenance backup-db` (or `pg_dump` as
   described in `deploy/README.md`). This can be restored into a fresh
   PostgreSQL 14 container.
2. An archive of the bundle's binaries and configuration. Exclude
   `mattermost/data/` from this archive and transfer that directory separately
   to the matching path on the destination. Keep the archive and database
   dump outside this directory and copy them to separate storage.

Do not archive the live PostgreSQL volume as a substitute for the logical dump.
For the tested destination restore procedure, use `restore-server.md` in the
backup set and `documents/restore-server.md` in the documents repository.
Backups contain private messages, uploads, configuration, and Caddy state;
restrict access, encrypt before external transfer, and never commit them to Git.

## Moving to another laptop

Follow the backup-set `restore-server.md` runbook. In brief: copy the bundle
archive and logical SQL dump, manually transfer `mattermost/data/`, unpack the
bundle, update `mmserver.env`, `caddy/Caddyfile`, and `calls-config.json` for
the new host, restore the database into a fresh PostgreSQL 14 container, then
start and verify Mattermost before changing DNS or port forwarding. Keep the
source server until the new instance is confirmed healthy.

## CLI administration

```bash
mattermost/bin/mmctl --local <command>       # requires enabling local mode
mattermost/bin/mattermost --help             # server subcommands
```
