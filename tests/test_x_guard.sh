#!/bin/bash
# Tests for x-guard.sh.
#
# 2026-12-07: kuhy moves to mesa-git (bleeding edge). The X server draws
# through glamor on zink -> NVK, so a broken Mesa snapshot means no X. The
# guard checks each X start; if X fails after a Mesa change it puts back the
# Mesa that last worked (or the repo Mesa), and if X still fails it opens
# Claude on a text console to fix it.

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
TARGET="$SCRIPT_DIR/../bin/x-guard.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

fail() {
	printf 'FAIL: %s\n' "$1" >&2
	exit 1
}

GOOD_LOG='[    12.100] X.Org X Server 1.21.1
[    12.900] (II) modeset(0): glamor X acceleration enabled on zink Vulkan 1.4(NVIDIA GeForce RTX 3090 (NVK GA102) (MESA_NVK))'
BAD_LOG='[    12.100] X.Org X Server 1.21.1
[    12.800] (EE) modeset(0): glamor initialization failed
[    12.900] (EE) Fatal server error:'

# A fresh scratch world: installed stack, package caches, X log, stubs.
setup() { # $1 = installed "name ver" lines
	rm -rf "$TMP/w"
	mkdir -p "$TMP/w/state" "$TMP/w/cache" "$TMP/w/yay/mesa-git"
	printf '%s\n' "$1" >"$TMP/w/installed"
	printf '%s\n' "$GOOD_LOG" >"$TMP/w/Xorg.0.log"
	: >"$TMP/w/events"
	# pacman stub: -Q lists the stack; -U/-S record the call and, like
	# the real thing, change what is installed (the X log follows a fix).
	cat >"$TMP/w/pacman" <<'EOF'
#!/bin/bash
case $1 in
-Q) cat "$W/installed" ;;
*)
	echo "pacman $*" >>"$W/events"
	[[ -n ${PACMAN_FAIL:-} ]] && exit 1
	[[ -n ${FIXED_LOG:-} ]] && printf '%s\n' "$FIXED_LOG" >"$W/Xorg.0.log.next"
	;;
esac
exit 0
EOF
	chmod +x "$TMP/w/pacman"
}

run() { # $1 = mode; env from the caller
	W="$TMP/w" \
		XG_STATE_DIR="$TMP/w/state" XG_RUN_DIR="$TMP/w/run" \
		XG_XLOG="$TMP/w/Xorg.0.log" \
		XG_PACMAN="$TMP/w/pacman" \
		XG_CACHE_DIRS="$TMP/w/cache $TMP/w/yay/*" \
		XG_DM_START=0 XG_BTIME=0 XG_WAIT="${XG_WAIT:-3}" XG_POLL=0.1 \
		XG_DM_FAILED_CMD="false" \
		XG_RESTART_CMD="echo restart >>$TMP/w/events; [[ -f $TMP/w/Xorg.0.log.next ]] && mv $TMP/w/Xorg.0.log.next $TMP/w/Xorg.0.log; true" \
		XG_CLAUDE_CMD="echo claude >>$TMP/w/events" \
		bash "$TARGET" "$1" 2>"$TMP/w/stderr"
}

repo_stack='mesa 1:26.3.1-3
vulkan-nouveau 1:26.3.1-3
lib32-mesa 1:26.3.1-3
lib32-vulkan-nouveau 1:26.3.1-3
vulkan-mesa-implicit-layers 1:26.3.1-3
mesa-utils 9.0.0-7'
git_stack='mesa-git 27.0.0_devel.1-1
lib32-mesa-git 27.0.0_devel.1-1'

repo_files() {
	local p
	for p in mesa vulkan-nouveau lib32-mesa lib32-vulkan-nouveau vulkan-mesa-implicit-layers; do
		touch "$TMP/w/cache/$p-1:26.3.1-3-x86_64.pkg.tar.zst" \
			"$TMP/w/cache/$p-1:26.3.1-3-x86_64.pkg.tar.zst.sig"
	done
}

# --- X works: the stack is saved as the last good one, files kept.
setup "$repo_stack"
repo_files
run check || fail "check with a working X must exit 0"
[[ $(cat "$TMP/w/state/good.list") == "$(grep -v mesa-utils <<<"$repo_stack")" ]] ||
	fail "good.list must hold the Mesa stack (and not mesa-utils): $(cat "$TMP/w/state/good.list")"
[[ $(find "$TMP/w/state/good" -name '*.pkg.tar.zst' | wc -l) == 5 ]] ||
	fail "the 5 package files of the good stack (implicit layers too) must be kept"
[[ -z $(find "$TMP/w/state/good" -name '*.sig') ]] || fail "signatures are not package files"
[[ ! -s "$TMP/w/events" ]] || fail "a working X needs no fix: $(cat "$TMP/w/events")"
[[ -f $TMP/w/run/x-ok ]] || fail "a working X must touch run/x-ok (x-boot-check waits for it)"

# --- Mesa changed (repo -> mesa-git) and X fails: put the good files back.
cp -R "$TMP/w/state" "$TMP/good-state"
rm -rf "$TMP/w/run"
printf '%s\n' "$git_stack" >"$TMP/w/installed"
printf '%s\n' "$BAD_LOG" >"$TMP/w/Xorg.0.log"
FIXED_LOG="$GOOD_LOG" run check || fail "a fixed X must exit 0: $(cat "$TMP/w/stderr")"
grep -q '^pacman -U --noconfirm --ask 4 .*/good/mesa-1:26.3.1-3-x86_64.pkg.tar.zst' "$TMP/w/events" ||
	fail "rollback must pacman -U the kept files: $(cat "$TMP/w/events")"
if [[ $(grep -c . "$TMP/w/events") != 2 ]] || ! grep -q '^restart' "$TMP/w/events"; then
	fail "rollback then one display restart: $(cat "$TMP/w/events")"
fi
grep -q claude "$TMP/w/events" && fail "Claude only when the fix did not work"
[[ -f $TMP/w/run/x-ok ]] || fail "X working after the fix must touch run/x-ok"

# --- No kept files (only a partial set): fall back to the repo Mesa.
setup "$git_stack"
cp "$TMP/good-state/good.list" "$TMP/w/state/good.list"
printf '%s\n' "$BAD_LOG" >"$TMP/w/Xorg.0.log"
FIXED_LOG="$GOOD_LOG" run check || fail "repo fix must exit 0: $(cat "$TMP/w/stderr")"
grep -qx 'pacman -S --noconfirm --ask 4 mesa vulkan-nouveau lib32-mesa lib32-vulkan-nouveau' "$TMP/w/events" ||
	fail "without kept files the repo Mesa goes back: $(cat "$TMP/w/events")"

# --- The kept files need a library that an upgrade took away (2026-12-23:
# libdisplay-info.so.3): they never get installed, the repo Mesa goes in.
setup "$git_stack"
printf 'vulkan-nouveau 1:26.3.1-3\n' >"$TMP/w/state/good.list"
mkdir -p "$TMP/w/state/good" "$TMP/w/pkg/usr/lib"
touch "$TMP/w/pkg/usr/lib/libvulkan_nouveau.so"
bsdtar -cf "$TMP/w/state/good/vulkan-nouveau-1:26.3.1-3-x86_64.pkg.tar.zst" -C "$TMP/w/pkg" usr
printf '#!/bin/bash\necho "	libdisplay-info.so.3 => not found"\n' >"$TMP/w/ldd"
chmod +x "$TMP/w/ldd"
printf '%s\n' "$BAD_LOG" >"$TMP/w/Xorg.0.log"
XG_LDD="$TMP/w/ldd" FIXED_LOG="$GOOD_LOG" run check || fail "repo fix must exit 0: $(cat "$TMP/w/stderr")"
grep -q 'pacman -U' "$TMP/w/events" && fail "a kept Mesa that does not load must not be installed"
grep -q '^pacman -S .* mesa vulkan-nouveau' "$TMP/w/events" ||
	fail "a kept Mesa that does not load -> the repo Mesa: $(cat "$TMP/w/events")"
grep -q 'libvulkan_nouveau.so needs libdisplay-info.so.3' "$TMP/w/stderr" ||
	fail "the log must name the missing library: $(cat "$TMP/w/stderr")"

# --- The fix does not help: Claude opens to fix it.
setup "$git_stack"
cp -R "$TMP/good-state/." "$TMP/w/state/"
printf '%s\n' "$BAD_LOG" >"$TMP/w/Xorg.0.log"
FIXED_LOG="$BAD_LOG" run check && fail "X still broken must exit non-zero"
[[ $(tail -1 "$TMP/w/events") == claude ]] || fail "still broken -> Claude: $(cat "$TMP/w/events")"
[[ -e $TMP/w/run/x-ok ]] && fail "broken X must not touch run/x-ok"
grep -q 'glamor initialization failed' "$TMP/w/state/report.txt" ||
	fail "the report for Claude must hold the X errors"
grep -q 'mesa-git 27.0.0_devel.1-1' "$TMP/w/state/report.txt" ||
	fail "the report must name the installed stack"

# --- Pacman fails (no network): straight on to Claude.
setup "$git_stack"
printf '%s\n' "$repo_stack" | grep -v mesa-utils >"$TMP/w/state/good.list"
printf '%s\n' "$BAD_LOG" >"$TMP/w/Xorg.0.log"
PACMAN_FAIL=1 run check && fail "failed pacman must exit non-zero"
[[ $(tail -1 "$TMP/w/events") == claude ]] || fail "failed pacman -> Claude: $(cat "$TMP/w/events")"

# --- X fails but Mesa did not change: Mesa is not the cause, keep it.
setup "$git_stack"
printf '%s\n' "$git_stack" >"$TMP/w/state/good.list"
printf '%s\n' "$BAD_LOG" >"$TMP/w/Xorg.0.log"
run check && fail "broken X must exit non-zero"
grep -q pacman "$TMP/w/events" && fail "same Mesa as the last good one: no package change"
[[ $(cat "$TMP/w/events") == claude ]] || fail "unknown cause -> Claude: $(cat "$TMP/w/events")"

# --- No good stack known yet (fresh install): never guess, ask Claude.
setup "$git_stack"
printf '%s\n' "$BAD_LOG" >"$TMP/w/Xorg.0.log"
run check && fail "broken X must exit non-zero"
[[ $(cat "$TMP/w/events") == claude ]] || fail "no good stack -> Claude: $(cat "$TMP/w/events")"

# --- X never writes a log for this start (stale log from before): broken.
setup "$repo_stack"
printf '%s\n' "$repo_stack" | grep -v mesa-utils >"$TMP/w/state/good.list"
XG_WAIT=1 W="$TMP/w" XG_STATE_DIR="$TMP/w/state" XG_RUN_DIR="$TMP/w/run" XG_XLOG="$TMP/w/Xorg.0.log" \
	XG_PACMAN="$TMP/w/pacman" XG_CACHE_DIRS="$TMP/w/cache" XG_DM_START=500 XG_BTIME=0 \
	XG_POLL=0.1 XG_DM_FAILED_CMD=false XG_RESTART_CMD="echo restart >>$TMP/w/events" \
	XG_CLAUDE_CMD="echo claude >>$TMP/w/events" bash "$TARGET" check 2>/dev/null &&
	fail "an X log older than this display-manager start is not a working X"
[[ $(cat "$TMP/w/events") == claude ]] || fail "no fresh X -> Claude: $(cat "$TMP/w/events")"

# --- xorg-server 26 stamps the log with local time, not seconds since boot
# (2026-12-23: a working X counted as failed, and Mesa was rolled back).
# DM_START is a day after boot, so the year read as seconds would be "old".
dated_log() { # $1 = epoch of the stamps, $2 = the glamor line
	local at
	at=$(date -d "@$1" '+%F %T')
	printf '[%s] \nX.Org X Server 1.26.1\n[%s] (II) modeset(0): %s\n' "$at" "$at" "$2" >"$TMP/w/Xorg.0.log"
}
run_dated() {
	XG_WAIT=1 W="$TMP/w" XG_STATE_DIR="$TMP/w/state" XG_RUN_DIR="$TMP/w/run" XG_XLOG="$TMP/w/Xorg.0.log" \
		XG_PACMAN="$TMP/w/pacman" XG_CACHE_DIRS="$TMP/w/cache" XG_DM_START=86400 XG_BTIME="$1" \
		XG_POLL=0.1 XG_DM_FAILED_CMD=false XG_RESTART_CMD="echo restart >>$TMP/w/events" \
		XG_CLAUDE_CMD="echo claude >>$TMP/w/events" bash "$TARGET" check 2>"$TMP/w/stderr"
}
boot=$(($(date +%s) - 90000))
setup "$repo_stack"
printf '%s\n' "$git_stack" >"$TMP/w/state/good.list"
dated_log $((boot + 86400)) 'glamor X acceleration enabled on zink'
run_dated "$boot" || fail "a working X with a dated log must exit 0: $(cat "$TMP/w/stderr")"
[[ ! -s $TMP/w/events ]] || fail "a working X with a dated log needs no fix: $(cat "$TMP/w/events")"
[[ -f $TMP/w/run/x-ok ]] || fail "a working X with a dated log must touch run/x-ok"

setup "$repo_stack"
printf '%s\n' "$repo_stack" | grep -v mesa-utils >"$TMP/w/state/good.list"
dated_log $((boot + 86400)) 'glamor initialization failed'
run_dated "$boot" && fail "a failed glamor in a dated log must exit non-zero"
[[ $(cat "$TMP/w/events") == claude ]] || fail "failed dated log -> Claude: $(cat "$TMP/w/events")"

setup "$repo_stack"
printf '%s\n' "$repo_stack" | grep -v mesa-utils >"$TMP/w/state/good.list"
dated_log $((boot + 80000)) 'glamor X acceleration enabled on zink'
run_dated "$boot" && fail "a dated log older than this display-manager start is not a working X"
[[ $(cat "$TMP/w/events") == claude ]] || fail "stale dated log -> Claude: $(cat "$TMP/w/events")"

# --- A failed display manager is broken at once, whatever the log says.
setup "$repo_stack"
printf '%s\n' "$repo_stack" | grep -v mesa-utils >"$TMP/w/state/good.list"
printf '[    12.100] X.Org X Server 1.21.1\n' >"$TMP/w/Xorg.0.log"
XG_WAIT=30 W="$TMP/w" XG_STATE_DIR="$TMP/w/state" XG_RUN_DIR="$TMP/w/run" XG_XLOG="$TMP/w/Xorg.0.log" \
	XG_PACMAN="$TMP/w/pacman" XG_CACHE_DIRS="$TMP/w/cache" XG_DM_START=0 XG_BTIME=0 \
	XG_POLL=0.1 XG_DM_FAILED_CMD=true XG_RESTART_CMD=true \
	XG_CLAUDE_CMD="echo claude >>$TMP/w/events" timeout 10 bash "$TARGET" check 2>/dev/null &&
	fail "failed display manager must exit non-zero"
[[ $(cat "$TMP/w/events") == claude ]] || fail "failed display manager -> Claude (fast)"

echo "test_x_guard: ok"
