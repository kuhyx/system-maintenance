#!/bin/bash
# Tests for gpu-hang-recover.sh.
#
# 2026-12-07 19:23: nouveau (RTX 3090, GSP) hit an MMU fault and killed
# Xorg's GPU channel ("Xorg[1020]: channel 4 killed!"). The screen froze
# while the system ran on, and the only way out was a hard reset, which
# killed a kernel build. The recovery restarts the display manager by itself.

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
TARGET="$SCRIPT_DIR/../bin/gpu-hang-recover.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

fail() {
	printf 'FAIL: %s\n' "$1" >&2
	exit 1
}

run() { # $1 = kernel log lines; prints restart count
	printf '%s\n' "$1" >"$TMP/log"
	: >"$TMP/restarts"
	GPU_HANG_LOG_CMD="cat $TMP/log" \
		GPU_HANG_RESTART_CMD="echo restart >>$TMP/restarts" \
		GPU_HANG_MIN_INTERVAL="${2:-300}" \
		bash "$TARGET"
	wc -l <"$TMP/restarts"
}

real='nouveau 0000:01:00.0: fifo:c00000:0004:0004:[Xorg[1020]] errored - disabling channel
nouveau 0000:01:00.0: Xorg[1020]: channel 4 killed!'
[[ "$(run "$real")" == 1 ]] || fail "Xorg channel killed must restart the display"

[[ "$(run 'nouveau 0000:01:00.0: Xwayland[77]: channel 2 killed!')" == 1 ]] ||
	fail "Xwayland channel killed must restart the display"

[[ "$(run 'nouveau 0000:01:00.0: steam[4242]: channel 9 killed!')" == 0 ]] ||
	fail "another program's channel is its own crash, not a frozen screen"

[[ "$(run 'nouveau 0000:01:00.0: gsp: mmu fault queued')" == 0 ]] ||
	fail "a fault alone (no killed display channel) must not restart"

twice="$real
$real"
[[ "$(run "$twice" 300)" == 1 ]] || fail "two kills within the interval restart once"
[[ "$(run "$twice" 0)" == 2 ]] || fail "with no interval each kill restarts"

echo "ok: gpu-hang-recover"
