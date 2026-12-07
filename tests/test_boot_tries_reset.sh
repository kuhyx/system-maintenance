#!/bin/bash
# Tests for boot-tries-reset.sh and its pacman hook.
#
# 2026-12-07: linux-mainline is the default boot entry with 3 boot tries;
# after 3 failed boots systemd-boot boots linux instead. Each update of
# linux-mainline must get the 3 tries back, whatever state the entry is in.

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
TARGET="$SCRIPT_DIR/../bin/boot-tries-reset.sh"
HOOK="$SCRIPT_DIR/../pacman-hooks/linux-mainline-boot-tries.hook"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

fail() {
	printf 'FAIL: %s\n' "$1" >&2
	exit 1
}

# $1 = entry file to start with ("" = none); prints the entries afterwards.
run() {
	rm -rf "$TMP/e"
	mkdir -p "$TMP/e"
	echo 'title Arch Linux (linux)' >"$TMP/e/linux.conf"
	[[ -z $1 ]] || echo 'title Arch Linux (linux-mainline)' >"$TMP/e/$1"
	BOOT_ENTRIES="$TMP/e" bash "$TARGET" linux-mainline >/dev/null
	(cd "$TMP/e" && printf '%s\n' * | LC_ALL=C sort | tr '\n' ' ')
}

expect() { # $1 = start entry, $2 = entries expected afterwards
	local got
	got=$(run "$1") || fail "start '$1': exited non-zero"
	[[ $got == "$2" ]] || fail "start '$1': got '$got', want '$2'"
}

# Good (blessed) entry, mid-tries, bad and fresh entries all end at +3.
expect linux-mainline.conf 'linux-mainline+3.conf linux.conf '
expect linux-mainline+1-2.conf 'linux-mainline+3.conf linux.conf '
expect linux-mainline+0-3.conf 'linux-mainline+3.conf linux.conf '
expect linux-mainline+3.conf 'linux-mainline+3.conf linux.conf '
# No entry yet: nothing created, not an error (pacman must not fail).
expect '' 'linux.conf '
# Content survives the rename.
run linux-mainline+0-3.conf >/dev/null
grep -q 'linux-mainline' "$TMP/e/linux-mainline+3.conf" || fail "entry content lost"

# Two entries for one kernel: refuse rather than guess which one boots.
rm -rf "$TMP/e" && mkdir -p "$TMP/e"
: >"$TMP/e/linux-mainline.conf"
: >"$TMP/e/linux-mainline+1-2.conf"
if BOOT_ENTRIES="$TMP/e" bash "$TARGET" linux-mainline 2>/dev/null; then
	fail "two entries: should exit non-zero"
fi
[[ -e $TMP/e/linux-mainline.conf && -e $TMP/e/linux-mainline+1-2.conf ]] ||
	fail "two entries: files were touched"

# The hook fires on linux-mainline installs and upgrades and runs the script.
grep -qx 'Target = linux-mainline' "$HOOK" || fail "hook target"
grep -qx 'Operation = Upgrade' "$HOOK" || fail "hook misses upgrades"
grep -qx 'Exec = /usr/local/bin/boot-tries-reset.sh linux-mainline' "$HOOK" ||
	fail "hook exec path"

echo "boot-tries-reset: ok"
