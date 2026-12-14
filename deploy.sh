#!/usr/bin/env bash
# deploy.sh — manual build & deploy pipeline for the custom Mattermost server
#
# Pipeline:
#   [1] locate project folder       [3] deploy: stop stack, sync release, start stack
#   [2] optional rebuild -> tarball [4] health check & report
#
# Usage:  ./deploy.sh              interactive
#         ./deploy.sh --rebuild    rebuild server without asking (webapp still asked)
#         ./deploy.sh --no-rebuild deploy the newest existing tarball
set -euo pipefail

DEPLOY_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUNDLE_DIR="$DEPLOY_DIR/bundle/mattermost-portable"
RELEASES_DIR="$DEPLOY_DIR/releases"
DEFAULT_PROJECT="$HOME/Mattermost/mattermost"
KEEP_RELEASES=5

REBUILD="ask"
case "${1:-}" in
    --rebuild)    REBUILD="yes" ;;
    --no-rebuild) REBUILD="no" ;;
    "") ;;
    *) echo "Usage: $0 [--rebuild|--no-rebuild]"; exit 1 ;;
esac

BOLD=$'\e[1m'; GREEN=$'\e[32m'; RED=$'\e[31m'; YELLOW=$'\e[33m'; RESET=$'\e[0m'
step() { echo; echo "${BOLD}==> $*${RESET}"; }
ok()   { echo "  ${GREEN}✔${RESET} $*"; }
warn() { echo "  ${YELLOW}•${RESET} $*"; }
fail() { echo "  ${RED}✘ $*${RESET}" >&2; exit 1; }
confirm() { local a; read -r -p "  $1 [y/N] " a; [[ "$a" =~ ^[Yy] ]]; }

# ------------------------------------------------------- [1] Project folder
step "[1/4] Locating project"
PROJECT="$DEFAULT_PROJECT"
if [[ -f "$PROJECT/server/Makefile" ]]; then
    read -r -p "  Project found at $PROJECT — use it? [Y/n] " a
    [[ "$a" =~ ^[Nn] ]] && PROJECT=""
else
    warn "No project at $DEFAULT_PROJECT"
    PROJECT=""
fi
while [[ -z "$PROJECT" ]]; do
    read -r -p "  Enter path to the mattermost repo: " PROJECT
    PROJECT="${PROJECT/#\~/$HOME}"
    [[ -f "$PROJECT/server/Makefile" ]] || { warn "No server/Makefile under '$PROJECT'"; PROJECT=""; }
done
ok "Project: $PROJECT ($(git -C "$PROJECT" describe --tags --always 2>/dev/null || echo 'not a git repo'))"

# ------------------------------------------------------------- [2] Rebuild
step "[2/4] Build"
mkdir -p "$RELEASES_DIR"
if [[ "$REBUILD" == "ask" ]]; then
    if confirm "Rebuild the project?"; then REBUILD="yes"; else REBUILD="no"; fi
fi

if [[ "$REBUILD" == "yes" ]]; then
    export PATH="$HOME/.local/go/bin:$PATH"
    command -v go >/dev/null || fail "Go not found (expected in ~/.local/go/bin)"

    if confirm "Also rebuild the webapp (slow)?"; then
        export NVM_DIR="$HOME/.nvm"
        # nvm is not nounset-safe: an unset-var expansion inside it aborts the
        # whole script even with `|| true`, so relax -u around it.
        set +u
        # shellcheck disable=SC1091
        [[ -s "$NVM_DIR/nvm.sh" ]] && . "$NVM_DIR/nvm.sh" >/dev/null 2>&1 || true
        nvm use "$(cat "$PROJECT/webapp/.nvmrc" 2>/dev/null || echo default)" >/dev/null 2>&1 || nvm use default >/dev/null 2>&1 || true
        set -u
        command -v node >/dev/null || fail "Node not found (nvm)"
        echo "  Building webapp..."
        make -C "$PROJECT/webapp" dist
    fi

    echo "  Building server binaries..."
    (cd "$PROJECT/server" && make build-linux-amd64)

    echo "  Packaging release..."
    (cd "$PROJECT/server" && make package-prep)
    (cd "$PROJECT/server" && DIST_PATH_GENERIC=dist/linux_amd64/mattermost CURRENT_PACKAGE_ARCH=linux_amd64 \
        MM_BIN_NAME=mattermost MMCTL_BIN_NAME=mmctl \
        make package-general)
    tar -C "$PROJECT/server/dist/linux_amd64" -czf "$PROJECT/server/dist/mattermost-team-linux-amd64.tar.gz" \
        mattermost ../mattermost 2>/dev/null

    TARBALL="$RELEASES_DIR/mattermost-$(date +%Y%m%d-%H%M%S).tar.gz"
    mv "$PROJECT/server/dist/mattermost-team-linux-amd64.tar.gz" "$TARBALL"
    ok "Built $(basename "$TARBALL") ($(du -h "$TARBALL" | cut -f1))"

    # prune old releases
    ls -1t "$RELEASES_DIR"/mattermost-*.tar.gz 2>/dev/null | tail -n +$((KEEP_RELEASES + 1)) | xargs -r rm -f
else
    TARBALL="$(ls -1t "$RELEASES_DIR"/mattermost-*.tar.gz 2>/dev/null | head -1 || true)"
    [[ -n "$TARBALL" ]] || fail "No tarball in $RELEASES_DIR — rerun with rebuild"
    ok "Using existing $(basename "$TARBALL")"
fi

# --------------------------------------------------------------- [3] Deploy
step "[3/4] Deploying"
MM_TARGET="$BUNDLE_DIR/mattermost"
FIRST_DEPLOY="no"; [[ -d "$MM_TARGET/bin" ]] || FIRST_DEPLOY="yes"

if [[ -x "$BUNDLE_DIR/mmserver" && "$FIRST_DEPLOY" == "no" ]]; then
    echo "  Stopping running stack..."
    "$BUNDLE_DIR/mmserver" stop || true
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
tar -C "$TMP" -xzf "$TARBALL"

if [[ "$FIRST_DEPLOY" == "yes" ]]; then
    mkdir -p "$BUNDLE_DIR"
    cp -a "$TMP/mattermost" "$MM_TARGET"
    ok "First deploy: full release installed"
else
    # replace code, keep config/ data/ logs/ (user state)
    for d in bin client i18n fonts templates prepackaged_plugins; do
        [[ -d "$TMP/mattermost/$d" ]] || continue
        rm -rf "$MM_TARGET/$d"
        cp -a "$TMP/mattermost/$d" "$MM_TARGET/$d"
    done
    ok "Release synced (config/, data/, logs/ preserved)"
fi

[[ -x "$BUNDLE_DIR/mmserver" ]] || fail "Missing $BUNDLE_DIR/mmserver control script"
echo "  Starting stack (postgres → mattermost)..."
"$BUNDLE_DIR/mmserver" start

# --------------------------------------------------------- [4] Health check
step "[4/4] Health check"
MM_PORT="${MM_PORT:-8065}"
PING_URL="http://localhost:${MM_PORT}/api/v4/system/ping"
STATUS="FAIL"
for _ in $(seq 1 10); do
    if curl -fsS "$PING_URL" 2>/dev/null | grep -q '"status":"OK"'; then STATUS="OK"; break; fi
    sleep 2
done
VERSION="$(curl -fsS -D - -o /dev/null "$PING_URL" 2>/dev/null | tr -d '\r' | awk -F': ' '/^X-Version-Id/{print $2}')"

echo
echo "${BOLD}================ DEPLOYMENT REPORT ================${RESET}"
echo "  Release   : $(basename "$TARBALL")"
echo "  Version   : ${VERSION:-unknown}"
echo "  Endpoint  : http://localhost:${MM_PORT}"
if [[ "$STATUS" == "OK" ]]; then
    echo "  Health    : ${GREEN}REACHABLE — status OK${RESET}"
else
    echo "  Health    : ${RED}NOT REACHABLE${RESET} — check: $BUNDLE_DIR/mmserver logs"
fi
echo "${BOLD}===================================================${RESET}"
[[ "$STATUS" == "OK" ]]
