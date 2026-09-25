#!/usr/bin/env bash
# devserver.sh — test/dev Mattermost server built FROM SOURCE, sharing the LIVE
# production database of the portable bundle.
#
#   ⚠️  The dev server talks to the SAME Postgres as production (user's choice).
#       - Any DB migration present in the source tree is applied to the live DB
#         on dev startup. A safety pg_dump is taken before every start.
#       - Dev writes (posts, statuses, config-independent data) are visible to
#         real users immediately.
#       - Plugins are DISABLED on the dev instance (the prod calls plugin owns
#         UDP/TCP 8445; running it twice would clash).
#
# Usage: ./devserver.sh start|stop|restart|status|logs|backup
#
# Dev instance:  http://localhost:8067  (prod: :8065 direct, :8443 Caddy TLS)
# Local mode:    /tmp/mattermost_dev_local.socket
#     e.g.  MMCTL_LOCAL_SOCKET_PATH=/tmp/mattermost_dev_local.socket mmctl --local ...

set -euo pipefail

DEPLOY_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUNDLE_DIR="$DEPLOY_DIR/bundle/mattermost-portable"
SRC_DIR="$HOME/Mattermost/mattermost"
BACKUP_DIR="$BUNDLE_DIR/backups"
KEEP_DEV_BACKUPS=5

DEV_PORT="${DEV_PORT:-8067}"
DEV_SITE_URL="${DEV_SITE_URL:-http://localhost:${DEV_PORT}}"
PG_CONTAINER="${PG_CONTAINER:-mm-postgres}"
PG_USER="${PG_USER:-mmuser}"
PG_PASSWORD="${PG_PASSWORD:-mmuser_password}"
PG_DB="${PG_DB:-mattermost}"
PG_PORT="${PG_PORT:-5432}"

PID_FILE=/tmp/mattermost-dev.pid
LOG_FILE=/tmp/mattermost-dev.log
DEV_SOCKET=/tmp/mattermost_dev_local.socket
DEV_BIN=bin/mattermost-dev

GREEN=$'\e[32m'; RED=$'\e[31m'; YELLOW=$'\e[33m'; RESET=$'\e[0m'
ok()   { echo "${GREEN}✔${RESET} $*"; }
warn() { echo "${YELLOW}•${RESET} $*"; }
fail() { echo "${RED}✘ $*${RESET}" >&2; exit 1; }

running_pid() {
    [[ -f "$PID_FILE" ]] || return 1
    local pid; pid=$(cat "$PID_FILE")
    kill -0 "$pid" 2>/dev/null || return 1
    echo "$pid"
}

do_backup() {
    mkdir -p "$BACKUP_DIR"
    local out="$BACKUP_DIR/devstart-$(date +%Y%m%d-%H%M%S).sql.gz"
    echo "Backing up live DB before dev start..."
    docker exec "$PG_CONTAINER" pg_dump -U "$PG_USER" -d "$PG_DB" | gzip > "$out" \
        || fail "DB backup failed — refusing to start the dev server"
    ok "Backup: $out ($(du -h "$out" | cut -f1))"
    # keep only the newest KEEP_DEV_BACKUPS devstart backups
    ls -1t "$BACKUP_DIR"/devstart-*.sql.gz 2>/dev/null | tail -n "+$((KEEP_DEV_BACKUPS + 1))" | xargs -r rm -f
}

do_build() {
    echo "Building dev server from source ($(git -C "$SRC_DIR" describe --tags --always 2>/dev/null))..."
    export PATH="$HOME/.local/go/bin:$PATH"
    command -v go >/dev/null || fail "Go not found (expected in ~/.local/go/bin)"
    (cd "$SRC_DIR/server" && go build -buildvcs=false -trimpath \
        -tags 'sourceavailable production' \
        -ldflags '-X "github.com/mattermost/mattermost/server/public/model.BuildNumber=dev"' \
        -o "$DEV_BIN" ./cmd/mattermost) || fail "Build failed"
    ok "Built $SRC_DIR/server/$DEV_BIN"
}

do_start() {
    if pid=$(running_pid); then
        warn "Dev server already running (pid $pid) — $DEV_SITE_URL"
        exit 0
    fi
    curl -s -o /dev/null --max-time 2 "http://localhost:$PG_PORT" 2>/dev/null || true
    docker inspect -f '{{.State.Running}}' "$PG_CONTAINER" 2>/dev/null | grep -q true \
        || fail "Postgres container '$PG_CONTAINER' is not running — start production first (bundle mmserver start)"

    local src_migrations prod_migrations
    src_migrations=$(ls "$SRC_DIR/server/channels/db/migrations/postgres/" | tail -1)
    warn "Dev server shares the LIVE production database."
    warn "Newest migration in source tree: ${src_migrations%%_*} — it WILL be applied to the live DB if new."

    do_backup
    do_build

    # dev server serves the already-built webapp from the source tree
    [[ -d "$SRC_DIR/webapp/channels/dist" ]] || fail "webapp/channels/dist missing — build the webapp first (deploy.sh --rebuild or make -C webapp dist)"
    ln -sfn ../webapp/channels/dist "$SRC_DIR/server/client"

    # minimal dedicated config file; env vars below override everything that matters
    [[ -f "$SRC_DIR/server/config/config_dev.json" ]] || echo '{}' > "$SRC_DIR/server/config/config_dev.json"

    # allow websocket/CORS from localhost and every local IP (host/LAN access)
    local cors="http://localhost:$DEV_PORT http://127.0.0.1:$DEV_PORT $DEV_SITE_URL"
    for ip in $(hostname -I 2>/dev/null); do
        cors="$cors http://${ip}:${DEV_PORT}"
    done

    echo "Starting dev server on $DEV_SITE_URL ..."
    # exec inside the backgrounded subshell so $! is the real server pid
    (
        cd "$SRC_DIR/server"
        export MM_SERVICESETTINGS_SITEURL="$DEV_SITE_URL"
        export MM_SERVICESETTINGS_LISTENADDRESS=":$DEV_PORT"
        export MM_SQLSETTINGS_DATASOURCE="postgres://${PG_USER}:${PG_PASSWORD}@localhost:${PG_PORT}/${PG_DB}?sslmode=disable&connect_timeout=10"
        export MM_FILESETTINGS_DIRECTORY="$BUNDLE_DIR/mattermost/data/"
        export MM_PLUGINSETTINGS_ENABLE=false
        export MM_PLUGINSETTINGS_ENABLEUPLOADS=false
        export MM_JOBSETTINGS_RUNJOBS=false
        export MM_JOBSETTINGS_RUNSCHEDULER=false
        export MM_SERVICESETTINGS_ENABLELOCALMODE=true
        export MM_SERVICESETTINGS_LOCALMODESOCKETLOCATION="$DEV_SOCKET"
        export MM_TEAMSETTINGS_SITENAME="KGBChat DEV"
        export MM_LOGSETTINGS_ENABLEFILE=false
        export MM_SERVICESETTINGS_ALLOWCORSFROM="$cors"
        exec nohup "./$DEV_BIN" server --config config/config_dev.json > "$LOG_FILE" 2>&1
    ) &
    echo $! > "$PID_FILE"

    echo "Waiting for dev server (migrations may take a while)..."
    for _ in $(seq 1 120); do
        if curl -s -o /dev/null -w '%{http_code}' "http://localhost:$DEV_PORT/api/v4/system/ping" 2>/dev/null | grep -q 200; then
            ok "Dev server ready: $DEV_SITE_URL (pid $(cat "$PID_FILE"))"
            warn "Plugins are disabled on this instance. Logs: $0 logs"
            return
        fi
        running_pid >/dev/null || { tail -20 "$LOG_FILE"; fail "Dev server exited during startup — see $LOG_FILE"; }
        sleep 2
    done
    fail "Dev server did not become ready — see $LOG_FILE"
}

do_stop() {
    if pid=$(running_pid); then
        echo "Stopping dev server (pid $pid)..."
        kill "$pid"
        for _ in $(seq 1 30); do kill -0 "$pid" 2>/dev/null || break; sleep 1; done
        kill -0 "$pid" 2>/dev/null && kill -9 "$pid"
        rm -f "$PID_FILE"
        ok "Stopped"
    else
        warn "Dev server not running"
        rm -f "$PID_FILE"
    fi
}

case "${1:-}" in
    start)   do_start ;;
    stop)    do_stop ;;
    restart) do_stop; do_start ;;
    status)
        if pid=$(running_pid); then
            ok "Running (pid $pid) — $DEV_SITE_URL"
            curl -s -o /dev/null -w 'ping: %{http_code}\n' "http://localhost:$DEV_PORT/api/v4/system/ping" || true
        else
            warn "Not running"
        fi
        ;;
    logs)    exec tail -f "$LOG_FILE" ;;
    backup)  do_backup ;;
    *) echo "Usage: $0 start|stop|restart|status|logs|backup"; exit 1 ;;
esac
