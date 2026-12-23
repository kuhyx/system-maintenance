#!/bin/bash

# ============================================================================
# Install the repos-follow user timer (bin/repos-follow.sh). Not for the main
# PC: its folders in ~/src are where the work is done, and scripts/deploy.sh of
# each repo moves them. run_all.sh calls this on every other PC.
#
# Usage:  bin/install_repos_follow.sh            # install / refresh
#         bin/install_repos_follow.sh --remove   # disable and drop the timer
# ============================================================================

set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly REPO
readonly UNIT_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"

main() {
    if [[ "${1:-}" == "--remove" ]]; then
        systemctl --user disable --now repos-follow.timer 2>/dev/null || true
        rm -f "$UNIT_DIR/repos-follow.service" "$UNIT_DIR/repos-follow.timer"
        systemctl --user daemon-reload
        echo "repos-follow timer removed"
        return
    fi
    mkdir -p "$UNIT_DIR"
    sed "s|__REPO__|$REPO|g" "$REPO/systemd/repos-follow.service" >"$UNIT_DIR/repos-follow.service"
    cp "$REPO/systemd/repos-follow.timer" "$UNIT_DIR/repos-follow.timer"
    systemctl --user daemon-reload
    systemctl --user enable --now repos-follow.timer
    echo "repos-follow.timer enabled"
}

main "$@"
