#!/bin/bash

# ============================================================================
# Put a new PC on the shared package list, in one pasted line:
#
#   curl -fsSL https://raw.githubusercontent.com/kuhyx/system-maintenance/main/scripts/pkgsync_bootstrap.sh | bash
#
# Clones (or updates) ~/src/system-maintenance, installs the hourly pkgsync
# timer and runs the first sync now, so its report shows right away. The first
# sync removes nothing; it installs what the lists hold.
# ============================================================================

set -euo pipefail

readonly REPO_URL="https://github.com/kuhyx/system-maintenance"
readonly DEST="$HOME/src/system-maintenance"

main() {
    if [[ -d "$DEST/.git" ]]; then
        git -C "$DEST" pull -q --ff-only
    else
        mkdir -p "$(dirname "$DEST")"
        git clone -q "$REPO_URL" "$DEST"
    fi
    bash "$DEST/bin/install_pkgsync.sh"
    if ! sudo -n true 2>/dev/null; then
        echo "note: sudo asks for a password here, so the hourly timer cannot install"
        echo "      pacman packages; each run lists what failed in"
        echo "      ~/.local/state/pkgsync/report.txt"
    fi
    echo "first sync (can take a while: it installs what this PC lacks):"
    python3 "$DEST/bin/pkgsync.py" sync </dev/null || true
}

main "$@"
