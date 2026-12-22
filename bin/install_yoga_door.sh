#!/bin/bash

# ============================================================================
# Install the door for a new PC (setup/yoga_door.py) as a user service.
#
# Renders systemd/yoga-door.service with this checkout's real path, starts it
# and prints the line to type on the new PC. The door lets one PC in and
# then stays shut.
#
# Usage:  bin/install_yoga_door.sh            # install, or refresh
#         bin/install_yoga_door.sh --remove   # stop it; delete the unit, the
#                                             # door's ssh key, code and pin
# --remove keeps the prompt and the logs of the session: no secret is in
# them, and the session that runs --remove still writes its report there.
# ============================================================================

set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly REPO
readonly UNIT_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
readonly STATE_DIR="${YOGA_DOOR_STATE:-${XDG_STATE_HOME:-$HOME/.local/state}/yoga-door}"

remove() {
    systemctl --user disable --now yoga-door.service 2>/dev/null || true
    rm -f "$UNIT_DIR/yoga-door.service"
    systemctl --user daemon-reload
    rm -f "$STATE_DIR"/{id_ed25519,id_ed25519.pub,code,known_hosts,paired.json,wrong,locked}
    echo "yoga-door: the unit, the key, the code and the pin are gone"
}

main() {
    if [[ "${1:-}" == "--remove" ]]; then
        remove
        return
    fi
    mkdir -p "$UNIT_DIR"
    sed "s|__REPO__|$REPO|g" "$REPO/systemd/yoga-door.service" >"$UNIT_DIR/yoga-door.service"
    systemctl --user daemon-reload
    systemctl --user enable yoga-door.service
    systemctl --user restart yoga-door.service
    python3 "$REPO/setup/yoga_door.py" status
    # A firewall that drops the knock is said here, not found out on the new PC.
    python3 "$REPO/setup/yoga_door_fw.py" check || true
}

main "$@"
