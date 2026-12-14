#!/bin/bash

# ============================================================================
# Install the pkgsync user timer: every hour this PC follows packages/.
#
# Renders systemd/pkgsync.{service,timer} with this checkout's real path and
# enables the timer. The first sync on a PC removes nothing: it installs what
# the lists hold and only reports this PC's extra packages.
#
# Usage:  bin/install_pkgsync.sh            # install / refresh
#         bin/install_pkgsync.sh --remove   # disable and drop the timer
# ============================================================================

set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly REPO
readonly UNIT_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"

main() {
    if [[ "${1:-}" == "--remove" ]]; then
        systemctl --user disable --now pkgsync.timer 2>/dev/null || true
        rm -f "$UNIT_DIR/pkgsync.service" "$UNIT_DIR/pkgsync.timer"
        systemctl --user daemon-reload
        echo "pkgsync timer removed"
        return
    fi
    mkdir -p "$UNIT_DIR"
    sed "s|__REPO__|$REPO|g" "$REPO/systemd/pkgsync.service" > "$UNIT_DIR/pkgsync.service"
    cp "$REPO/systemd/pkgsync.timer" "$UNIT_DIR/pkgsync.timer"
    systemctl --user daemon-reload
    systemctl --user enable --now pkgsync.timer
    echo "pkgsync.timer enabled (next: $(systemctl --user show pkgsync.timer -p NextElapseUSecRealtime --value))"
}

main "$@"
