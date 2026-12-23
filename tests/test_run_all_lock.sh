#!/bin/bash
# Tests for the packages stage of run_all.sh when another pacman holds the
# lock (setup/run_all_pacman.sh: lock_wait, pac, lock_note). No real pacman
# and no real wait: both are functions here.

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)

fail() {
	printf 'FAIL: %s\n' "$1" >&2
	exit 1
}

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
export HOME="$TMP_DIR/home" XDG_STATE_HOME="$TMP_DIR/state" RUN_ALL_SRC="$TMP_DIR/src"
mkdir -p "$HOME" "$RUN_ALL_SRC"

# shellcheck source=../run_all.sh
source "$SCRIPT_DIR/../run_all.sh"
set -e
part "$(stage_part packages)"
part run_all_pacman
as_root() { "$@"; }
PACMAN_LOCK="$TMP_DIR/db.lck"
PACMAN_CONF="$TMP_DIR/pacman.conf"
printf '[options]\nIgnorePkg = godot\n' >"$PACMAN_CONF"

# --- the lock of a pacman that runs now: wait for it, ask again --------------
# sleep stands in for time: at the look number FREE_AT the other pacman is done.
SLEPT=0 FREE_AT=3 LOCK_LEFT=100
# shellcheck disable=SC2329  # lock_wait and pac call it
sleep() {
	SLEPT=$((SLEPT + 1))
	((SLEPT < FREE_AT)) || rm -f "$PACMAN_LOCK"
}
lock_wait >/dev/null || fail "no lock: nothing to wait for"
((SLEPT == 0 && LOCK_LEFT == 100)) || fail "no lock: no wait"
touch "$PACMAN_LOCK"
lock_wait >/dev/null || fail "the lock went away at the third look"
((SLEPT == 3 && LOCK_LEFT == 85)) || fail "three waits of 5 s, got $SLEPT waits and $LOCK_LEFT s left"
touch "$PACMAN_LOCK"
SLEPT=0 FREE_AT=99 LOCK_LEFT=10
lock_wait >/dev/null && fail "a lock held for longer than the run waits"
lock_wait >/dev/null && fail "no seconds left: the lock is still held"
((SLEPT == 2)) || fail "10 s are two waits and no third, got $SLEPT"
: >"$TMP_DIR/pacman.calls"
# shellcheck disable=SC2329  # pac calls it
pacman() { echo "pacman $*" >>"$TMP_DIR/pacman.calls"; }
pac -S one >/dev/null && fail "pac with the lock held and no seconds left"
[[ ! -s "$TMP_DIR/pacman.calls" ]] || fail "pac must not start pacman on a held lock"
[[ "$(lock_note)" == *"note     another pacman kept its lock"*"run this again"* ]] || fail "lock_note after the wait ran out"
SLEPT=0 FREE_AT=2 LOCK_LEFT=100
[[ -z "$(lock_note)" ]] || fail "lock_note with seconds left"
pac -S one >/dev/null || fail "pac after the wait"
[[ "$(<"$TMP_DIR/pacman.calls")" == "pacman -S one" && $SLEPT == 2 ]] || fail "pac starts pacman once, when the lock is gone"
# The Yoga, 08:18: no lock before the call, the wrapper refuses for the lock
# of an upgrade it started itself, and no lock when the call is back.
# REFUSE is what the first call of pacman says; the second one works.
# shellcheck disable=SC2329
pacman() {
	echo "pacman $*" >>"$TMP_DIR/pacman.calls"
	[[ "$1" != -Q ]] || { echo "godot 4.8-1"; return 0; }
	(($(grep -c -- ' -[SU] ' "$TMP_DIR/pacman.calls") > 1)) && return 0
	[[ "$REFUSE" != LOCKFILE ]] || touch "$PACMAN_LOCK"
	echo "$REFUSE"
	return 7
}
: >"$TMP_DIR/pacman.calls"
SLEPT=0 FREE_AT=99 REFUSE="Another pacman/pamac transaction is holding the database lock. Try again later."
pin_set godot 4.7.2-1 >/dev/null || fail "a pin that the lock of another pacman refused must be asked again"
[[ "$(grep -c 'x86_64' "$TMP_DIR/pacman.calls")" == 2 && $SLEPT == 1 ]] || fail "the same file twice: $(<"$TMP_DIR/pacman.calls")"
! grep -q -- '-any' "$TMP_DIR/pacman.calls" || fail "a refusal for the lock is no reason to ask for the other file"
: >"$TMP_DIR/pacman.calls"
SLEPT=0 REFUSE="error: could not lock database: File exists"
pac -S one >/dev/null || fail "pacman's own words for the lock"
: >"$TMP_DIR/pacman.calls"
SLEPT=0 FREE_AT=1 REFUSE=LOCKFILE
pac -S one >/dev/null || fail "no words, but the lock file of another pacman is there"
[[ "$(grep -c ' -S ' "$TMP_DIR/pacman.calls")" == 2 ]] || fail "asked again when the lock file was gone"
: >"$TMP_DIR/pacman.calls"
SLEPT=0 REFUSE="error: target not found: one" rc=0
pac -S one >/dev/null || rc=$?
[[ $rc == 7 && $SLEPT == 0 && "$(grep -c ' -S ' "$TMP_DIR/pacman.calls")" == 1 ]] ||
	fail "a failure that is not the lock: no second try, and pacman's exit code ($rc, $SLEPT)"
# The upgrade waits as well, and no call in the stage goes past pac.
: >"$TMP_DIR/pacman.calls"
touch "$PACMAN_LOCK"
SLEPT=0 FREE_AT=1
# shellcheck disable=SC2329
pacman() { [[ ! -e "$PACMAN_LOCK" ]] && echo "pacman $*" >>"$TMP_DIR/pacman.calls"; }
upgrade_all >/dev/null || fail "upgrade_all waits for the lock"
[[ "$(wc -l <"$TMP_DIR/pacman.calls")" == 2 && $SLEPT == 1 ]] || fail "upgrade_all: both calls, after one wait"
[[ "$(cat "$SCRIPT_DIR"/../setup/run_all_{stages,pacman}.sh | grep -c 'as_root pacman')" == 1 ]] ||
	fail "each pacman call as root in the packages stage goes through pac"
# The package sync starts when the lock is gone; a wait that ran out is said.
# shellcheck disable=SC2329,SC2030,SC2031
out="$(
	DRY=0
	mkdir -p "$STATE"
	step() { :; }
	python3() { if [[ -e "$PACMAN_LOCK" ]]; then echo "sync with the lock"; else echo "sync, no lock"; fi; }
	touch "$PACMAN_LOCK"
	SLEPT=0 FREE_AT=2
	stage_packages
	touch "$PACMAN_LOCK"
	FREE_AT=99 LOCK_LEFT=5
	stage_packages
	cat "$STATE/run.log"
)"
rm -rf "$XDG_STATE_HOME"
[[ "$out" == *"another pacman holds"*"sync, no lock"*"sync with the lock"* ]] || fail "the package sync waits for the lock: $out"
[[ "$(grep -c 'note     another pacman kept its lock' <<<"$out")" == 1 ]] || fail "one note, for the wait that ran out: $out"
rm -f "$PACMAN_LOCK"

echo "OK: run_all.sh lock tests passed"
