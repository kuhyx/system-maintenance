#!/bin/bash
# Test for the autorandr step of run_all.sh: autorandr 1.15 can crash at boot
# (EliteBook, 2026-12-23), and its unit then runs again by itself. systemd
# itself reads the file here, next to a unit like the one of the package.

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPO_DIR=$(cd -- "$SCRIPT_DIR/.." && pwd)

fail() {
	printf 'FAIL: %s\n' "$1" >&2
	exit 1
}

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
export HOME="$TMP_DIR/home" XDG_STATE_HOME="$TMP_DIR/state"
export RUN_ALL_AUTORANDR_CONF="$TMP_DIR/units/autorandr.service.d/10-retry.conf"
mkdir -p "$HOME" "$TMP_DIR/units"

# shellcheck source=../run_all.sh
source "$REPO_DIR/run_all.sh"
set -e
part run_all_stages
part run_all_pacman
mkdir -p "$STATE"
[[ "$(declare -f stage_packages)" == *autorandr_retry* ]] || fail "the packages stage must have the step"

HAS=1
pacman() { ((HAS)); }
as_root() { if [[ "$1" == systemctl ]]; then echo "$*" >>"$TMP_DIR/calls"; else "$@"; fi; }

HAS=0
[[ "$(autorandr_retry)" == *"  ok "* && ! -e "$RUN_ALL_AUTORANDR_CONF" ]] || fail "a PC with no autorandr gets no file"
HAS=1
[[ "$(DRY=1 autorandr_retry)" == *"  missing "* && ! -e "$RUN_ALL_AUTORANDR_CONF" ]] || fail "a dry run must not write"
[[ "$(autorandr_retry)" == *"  done "* ]] || fail "the file is not written"
grep -qx 'systemctl daemon-reload' "$TMP_DIR/calls" || fail "systemd must read the file again"
[[ "$(autorandr_retry)" == *"  ok "* ]] || fail "a second run must change nothing"

if command -v systemd-analyze >/dev/null; then
	printf '[Unit]\nStartLimitIntervalSec=5\nStartLimitBurst=1\n[Service]\nType=oneshot\nExecStart=/bin/true\n' >"$TMP_DIR/units/autorandr.service"
	said="$(SYSTEMD_UNIT_PATH="$TMP_DIR/units:" systemd-analyze verify "$TMP_DIR/units/autorandr.service" 2>&1 | grep autorandr || true)"
	[[ -z "$said" ]] || fail "systemd does not take the file: $said"
fi
echo "PASS: autorandr runs again after a crash"
