#!/bin/bash

# ============================================================================
# Install the failover (bin/failover.py) on this PC. setup/repos.conf runs it.
#
#   RUN_ALL_ROLE=main setup/failover_install.sh    the PC that runs them by default
#   setup/failover_install.sh                      the PC that steps in
#   setup/failover_install.sh refresh              only the programs, after a pull
#   setup/failover_install.sh check                passes when the units are in place
#   setup/failover_install.sh fresh                passes when the programs are too
#
# A PC keeps the role it got first. One with no key and no role has no part in
# this: the script does nothing there.
#
# The PC that steps in gets the programs of tutor, signal-bot and
# todoImplementer, all stopped: each has one outside account, and only
# failover.py starts them. Their own installers start them at once, so this
# script puts the same files in place itself.
#
# It needs these files from the main PC (scp): ~/.config/failover/key and
# firebase_auth.json, signal-bot/.env, ~/.config/todoImplementer,
# ~/.config/tutor/todo_token, app/lib/config/firebase_local.dart of tutor and
# todoImplementer. And ssh must know the main PC as `desktop`: tutor-peer.service
# opens the tutor of that PC here.
# ============================================================================

set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly REPO
readonly SRC="$HOME/src"
readonly CONFIG="$HOME/.config/failover"
readonly USER_UNITS="$HOME/.config/systemd/user"
readonly IMAGE="bbernhard/signal-cli-rest-api:1787779383-ci"
readonly ROOT_UNITS=(failover.service failover-resume.service)
readonly GATED=(signal-bot signal-api-watchdog signal-jsonrpc-rebind tutor todoimplementer todoimpl-tmux)
export PATH="$HOME/.local/bin:$PATH"

# has_page <app folder>: its web page is newer than its sources.
# More source folders may follow.
has_page() {
    local app="$1" page="$1/build/web/main.dart.js"
    shift
    [[ -f "$page" && -z "$(find "$app/lib" "$app/web" "$app/pubspec.lock" "$@" -newer "$page" -print -quit)" ]]
}

pages() {
    if ! has_page "$SRC/tutor/app" "$SRC/tutor/packages/tutor_core/lib"; then
        local build
        build="$(sed -n 's/^readonly WEB_BUILD="\(.*\)".*/\1/p' "$SRC/tutor/scripts/tutor_deploy.sh")"
        (cd "$SRC/tutor/app" && bash -c "$build")
    fi
    has_page "$SRC/todoImplementer/app" || (cd "$SRC/todoImplementer" && scripts/build_page.sh)
}

# heads: the commits the programs here were built from.
heads() {
    local repo
    for repo in signal-bot tutor todoImplementer; do git -C "$SRC/$repo" rev-parse HEAD; done
}

programs() {
    local unit
    mkdir -p "$USER_UNITS" "$HOME/.local/state/tutor" "$HOME/.local/lib/tutor-live"
    (cd "$SRC/signal-bot" && uv venv --quiet --allow-existing .venv && uv pip install --quiet -e .)
    (cd "$SRC/tutor" && scripts/setup_dev.sh >/dev/null)
    sudo pacman -S --needed --noconfirm bubblewrap passt nftables iproute2 jq perl-image-exiftool
    "$SRC/tutor/scripts/build_server.sh" "$SRC/tutor"
    ln -sfn "$SRC/tutor" "$HOME/.local/lib/tutor-live/current"

    for unit in signal-bot.service signal-api-watchdog.service signal-api-watchdog.timer signal-jsonrpc-rebind.service; do
        sed "s|@REPO_ROOT@|$SRC/signal-bot|g" "$SRC/signal-bot/scripts/$unit" >"$USER_UNITS/$unit"
    done
    install -m 644 "$SRC"/tutor/systemd/{tutor.service,tutor-peer.service} "$USER_UNITS/"
    [[ -s "$CONFIG/peer" ]] || echo desktop >"$CONFIG/peer"
    install -m 644 "$SRC"/todoImplementer/deploy/{todoimplementer.service,todoimpl-tmux.service,todoimpl.slice,todoimpl-side.slice} "$USER_UNITS/"
    cp -R "$SRC/todoImplementer/deploy/todoimpl-.slice.d" "$USER_UNITS/"
    mkdir -p "$USER_UNITS/todoimplementer.service.d"
    printf '[Service]\nEnvironment=TODOIMPL_RELAY=1\n' >"$USER_UNITS/todoimplementer.service.d/relay.conf"

    [[ -x "$HOME/.local/lib/todo-mcp/todo_mcp" ]] || bash "$SRC/todo/mcp/install.sh"
    systemctl --user enable --now todo-mcp.service

    # As signal_run_container in signal-bot/scripts/lib_signal.sh, not started.
    if ! docker inspect signal-api >/dev/null 2>&1; then
        mkdir -p "$HOME/services/signal-api"
        docker create --name signal-api --restart=no -p 9922:8080 \
            -v "$HOME/services/signal-api:/home/.local/share/signal-cli" \
            -e MODE=json-rpc -e JSON_RPC_TRUST_NEW_IDENTITIES=always "$IMAGE" >/dev/null
    fi
    pages
    systemctl --user daemon-reload
    systemctl --user enable --now tutor-peer.service
    heads >"$CONFIG/programs"
}

# The units start only while failover.py says so.
gates() {
    local unit
    for unit in "${GATED[@]}"; do
        mkdir -p "$USER_UNITS/$unit.service.d"
        printf '# system-maintenance/setup/failover_install.sh\n[Unit]\nConditionPathExists=%%t/failover/active\n' \
            >"$USER_UNITS/$unit.service.d/failover.conf"
    done
    systemctl --user daemon-reload
}

# unit_text <unit>: the unit file with the names of this PC in it.
unit_text() {
    sed "s|__HOME__|$HOME|g; s|__USER__|$(id -un)|g; s|__UID__|$(id -u)|g" "$REPO/systemd/$1"
}

daemon() {
    local unit
    "$REPO/bin/failover.py" status
    for unit in "${ROOT_UNITS[@]}"; do
        unit_text "$unit" | sudo tee "/etc/systemd/system/$unit" >/dev/null
    done
    sudo systemctl daemon-reload
    sudo systemctl enable "${ROOT_UNITS[@]}"
    sudo systemctl restart failover.service
}

# installed: the units and the gates on this PC are those of this commit.
installed() {
    local unit
    for unit in "${ROOT_UNITS[@]}"; do
        unit_text "$unit" | cmp -s - "/etc/systemd/system/$unit" || return 1
    done
    for unit in "${GATED[@]}"; do
        [[ -f "$USER_UNITS/$unit.service.d/failover.conf" ]] || return 1
    done
    systemctl is-active --quiet failover.service
}

main() {
    local role
    role="$(cat "$CONFIG/role" 2>/dev/null)" || role="${RUN_ALL_ROLE:-}"
    if [[ "$role" != main && ! -s "$CONFIG/key" ]]; then
        echo "no failover on this PC: it has no $CONFIG/key"
        return
    fi
    case "${1:-}" in
        refresh) programs; return ;;
        fresh) [[ "$(heads)" == "$(cat "$CONFIG/programs" 2>/dev/null)" ]]; return ;;
        check) installed; return ;;
    esac
    install -d -m 700 "$CONFIG"
    if [[ "$role" == main ]]; then
        [[ -s "$CONFIG/key" ]] || (umask 077 && openssl rand -hex 32 >"$CONFIG/key")
        [[ -s "$CONFIG/firebase_auth.json" ]] || cp -p "$HOME/.config/tutor/firebase_auth.json" "$CONFIG/"
        # They run already: the first step of failover.py must not stop them.
        if [[ ! -e "$CONFIG/role" ]]; then
            mkdir -p "$XDG_RUNTIME_DIR/failover"
            touch "$XDG_RUNTIME_DIR/failover/active"
        fi
        echo main >"$CONFIG/role"
    else
        echo standby >"$CONFIG/role"
        programs
    fi
    gates
    daemon
}

main "$@"
