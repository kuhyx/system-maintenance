#!/bin/bash

# ============================================================================
# Keep Helium in RAM with no window, so that a click opens one at once.
# setup/repos.conf runs it.
#
#   setup/helium_resident.sh          set it up, or bring it up to date
#   setup/helium_resident.sh check    passes when all of it is in place
#
# bin/helium_resident.py says what the service does. The slice file keeps the
# memory of Helium in RAM while builds want all of it: up to 2 GB, taken from
# the 8 GB that app.slice protects already. It limits no other program.
# ============================================================================

set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly REPO
readonly UNIT_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
readonly UNIT=helium-resident.service
# Chromium puts itself in this slice, whatever its brand is.
readonly RAM="$UNIT_DIR/app-org.chromium.Chromium.slice.d/ram.conf"
readonly BINARY="${BINARY:-/opt/helium-browser-bin/helium}"

[[ -x $BINARY ]] || { echo "no Helium on this PC: nothing to do" && exit 0; }

unit() { sed "s|__REPO__|$REPO|g" "$REPO/systemd/$UNIT"; }
ram() { printf '[Slice]\nMemoryLow=2G\n'; }

check() {
	local bad=0
	cmp -s <(unit) "$UNIT_DIR/$UNIT" || { echo "$UNIT_DIR/$UNIT differs from the repo" && bad=1; }
	cmp -s <(ram) "$RAM" || { echo "$RAM is missing or differs" && bad=1; }
	systemctl --user is-active --quiet "$UNIT" || { echo "$UNIT is not active" && bad=1; }
	return "$bad"
}

if [[ ${1:-} == check ]]; then
	check
	exit
fi
mkdir -p "$(dirname "$RAM")"
unit >"$UNIT_DIR/$UNIT"
ram >"$RAM"
systemctl --user daemon-reload
systemctl --user enable --quiet "$UNIT"
# restart: the code of the service may be newer than the one that runs.
systemctl --user restart "$UNIT"
check
echo "$UNIT runs"
