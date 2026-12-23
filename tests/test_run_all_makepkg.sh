#!/bin/bash
# Test for the makepkg step of run_all.sh: before the package sync, makepkg
# is set to pack a built package with zstd at its own level. An old install
# has `--ultra -20` there: on the EliteBook (2026-12-23) zstd then ran for
# over 105 of the 147 s that activitywatch-bin took. The real stage_packages
# runs here, with a stand-in for what needs a real PC.

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPO_DIR=$(cd -- "$SCRIPT_DIR/.." && pwd)

fail() {
	printf 'FAIL: %s\n' "$1" >&2
	exit 1
}

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
export HOME="$TMP_DIR/home" XDG_STATE_HOME="$TMP_DIR/state" RUN_ALL_PACMAN_LOCK="$TMP_DIR/db.lck"
export RUN_ALL_MAKEPKG_CONF="$TMP_DIR/makepkg.conf"
unset XDG_CONFIG_HOME
CONF="$RUN_ALL_MAKEPKG_CONF"
ADDED="$CONF.d/90-zstd-level.conf"
mkdir -p "$HOME"

# shellcheck source=../run_all.sh
source "$REPO_DIR/run_all.sh"
set -e
part run_all_stages
part run_all_pacman
mkdir -p "$STATE"

# The stage: each step but the one of makepkg is only named, and the package
# sync says what the zstd command is when it starts.
eval "real_$(declare -f step)"
step() {
	[[ "$1" == makepkg\ * ]] || { echo "step $1"; return 0; }
	real_step "$@"
}
setup_file() { return 1; }
as_root() { "$@"; }
python3() {
	[[ "$*" != *pkgsync.py* ]] || { echo "sync starts, zstd: $(makepkg_zstd_words | tr '\n' ' ')" >&3; return 0; }
	command python3 "$@"
}
# new_pc <zstd words>: a makepkg.conf with that line and no .d folder. Its
# first line reads a variable that is not set, as a real file may.
new_pc() {
	rm -rf "$CONF.d"
	# shellcheck disable=SC2016
	printf 'CFLAGS="-O2 $OWN_FLAGS"\nCOMPRESSZST=(%s)\n' "$1" >"$CONF"
}
# What the real makepkg reads from the same files, where this PC has it.
makepkg_reads() (
	set +eu
	source /usr/share/makepkg/util/config.sh && load_makepkg_config "$CONF" && echo "${COMPRESSZST[*]}"
)

# The line of an old install: a dry run writes nothing, a real run writes the
# new line before the sync, and makepkg.conf itself stays.
new_pc 'zstd -c -T0 --ultra -20 -'
before="$(cat "$CONF")"
out="$(DRY=1 stage_packages 3>&1)"
[[ "$out" == *"missing  makepkg packs at zstd's own level"* ]] || fail "a dry run names the step: $out"
[[ ! -e "$CONF.d" ]] || fail "a dry run must not write"
out="$(stage_packages 3>&1)"
[[ "$out" == *"done     makepkg packs at zstd's own level"* ]] || fail "the old line: $out"
[[ "$out" == *"sync starts, zstd: zstd -c -T0 - "* ]] || fail "the new line is there before the sync: $out"
[[ "$(cat "$CONF")" == "$before" ]] || fail "makepkg.conf must stay as it is"
if [[ -r /usr/share/makepkg/util/config.sh ]]; then
	[[ "$(makepkg_reads)" == "zstd -c -T0 -" ]] || fail "makepkg reads: $(makepkg_reads)"
fi
# The second run has nothing to do.
stamp="$(stat -c %y "$ADDED")"
out="$(stage_packages 3>&1)"
[[ "$out" == *"ok       makepkg packs at zstd's own level"* ]] || fail "the second run: $out"
[[ "$(stat -c %y "$ADDED")" == "$stamp" ]] || fail "the second run must not write"

# A high level with no --ultra is slow too.
new_pc 'zstd -c -T0 -19 -'
out="$(stage_packages 3>&1)"
[[ "$out" == *"done     makepkg packs"* && -e "$ADDED" ]] || fail "level 19: $out"

# The line of a new install, a level under 10, and a PC with no makepkg.conf
# are fine: nothing is written.
for words in 'zstd -c -T0 -' 'zstd -c -T0 -9 -' ''; do
	new_pc "$words"
	[[ -n "$words" ]] || rm -f "$CONF"
	out="$(stage_packages 3>&1)"
	[[ "$out" == *"ok       makepkg packs"* ]] || fail "'$words' is fine: $out"
	[[ ! -e "$CONF.d" ]] || fail "'$words': nothing to write"
done

# A file of the folder that comes later and sets the old level again: the
# step says that it failed.
new_pc 'zstd -c -T0 -'
mkdir -p "$CONF.d"
echo 'COMPRESSZST=(zstd -c -T0 --ultra -20 -)' >"$CONF.d/99-own.conf"
out="$(stage_packages 3>&1)"
[[ "$out" == *"FAILED   makepkg packs"* ]] || fail "a later file with the old level: $out"

echo "OK: run_all.sh makepkg tests passed"
