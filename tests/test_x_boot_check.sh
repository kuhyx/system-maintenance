#!/bin/bash
# Tests for x-boot-check.sh and its unit.
#
# 2026-12-07: a boot with tries left counts as good only once x-guard saw X
# work; otherwise it fails and the unit reboots into the next boot try.

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
TARGET="$SCRIPT_DIR/../bin/x-boot-check.sh"
UNIT="$SCRIPT_DIR/../systemd/x-boot-check.service"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

fail() {
	printf 'FAIL: %s\n' "$1" >&2
	exit 1
}

check() { XBC_RUN_DIR="$TMP/run" XBC_TIMEOUT="$1" XBC_POLL=0.1 bash "$TARGET" 2>/dev/null >/dev/null; }

# X already works: good at once.
mkdir -p "$TMP/run" && touch "$TMP/run/x-ok"
check 1 || fail "x-ok present must exit 0"

# X never works: fails after the timeout (and not long after it).
rm -f "$TMP/run/x-ok"
start=$SECONDS
check 1 && fail "no x-ok must exit non-zero"
((SECONDS - start <= 3)) || fail "must give up at the timeout"

# X comes up while it waits: good.
(sleep 0.5 && touch "$TMP/run/x-ok") &
check 5 || fail "x-ok appearing during the wait must exit 0"
wait

# The unit: before boot-complete, required by it, reboots on failure, and
# only on a counted boot (no reboot loop on an entry without tries).
grep -qx 'Before=boot-complete.target' "$UNIT" || fail "unit must run before boot-complete.target"
grep -qx 'RequiredBy=boot-complete.target' "$UNIT" || fail "boot-complete must require the unit"
grep -qx 'FailureAction=reboot' "$UNIT" || fail "a failed check must reboot"
grep -qx 'ConditionPathExists=/sys/firmware/efi/efivars/LoaderBootCountPath-4a67b082-0a4c-41cf-b6c7-440b29bb8c4f' "$UNIT" ||
	fail "unit must only run on a boot with tries left"
grep -qx 'ExecStart=/usr/local/bin/x-boot-check.sh' "$UNIT" || fail "unit exec path"

echo "x-boot-check: ok"
