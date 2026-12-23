#!/bin/bash
# Test for the yay step of run_all.sh: before the package sync, yay is set to
# clone one AUR repo at a time. With its default the AUR server reset 56 of
# 143 clones on the EliteBook (2026-12-23) and yay installed nothing. The
# real stage_packages runs here, with a stand-in for what needs a real PC.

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
unset XDG_CONFIG_HOME
CONF="$HOME/.config/yay/config.json"
mkdir -p "$HOME"

# shellcheck source=../run_all.sh
source "$REPO_DIR/run_all.sh"
set -e
part run_all_stages
part run_all_pacman
mkdir -p "$STATE"

# The stage: each step but the one of yay is only named, and the package sync
# says what the yay file holds when it starts.
eval "real_$(declare -f step)"
step() {
	[[ "$1" == yay\ * ]] || { echo "step $1"; return 0; }
	real_step "$@"
}
setup_file() { return 1; }
python3() {
	[[ "$*" != *pkgsync.py* ]] || { echo "sync starts, yay file: $(tr -d ' \t\n' <"$CONF" 2>/dev/null)" >&3; return 0; }
	command python3 "$@"
}

# A new PC, no yay file: a dry run writes nothing, a real run writes it first.
out="$(DRY=1 stage_packages 3>&1)"
[[ "$out" == *"missing  yay fetches one AUR repo at a time"* ]] || fail "a dry run names the step: $out"
[[ ! -e "$CONF" ]] || fail "a dry run must not write"
out="$(stage_packages 3>&1)"
[[ "$out" == *'sync starts, yay file: {"maxconcurrentdownloads":1}'* ]] || fail "the file is there before the sync: $out"
# The second run has nothing to do.
out="$(stage_packages 3>&1)"
[[ "$out" == *"ok       yay fetches one AUR repo at a time"* ]] || fail "the second run: $out"

# A file with other keys keeps them.
printf '{"devel": true, "maxconcurrentdownloads": 0}\n' >"$CONF"
stage_packages >/dev/null 3>&1
[[ "$(tr -d ' \t\n' <"$CONF")" == '{"devel":true,"maxconcurrentdownloads":1}' ]] || fail "the other keys: $(cat "$CONF")"

# A file that is not JSON is not replaced, and the step says that it failed.
echo 'not json' >"$CONF"
out="$(stage_packages 3>&1)"
[[ "$out" == *"FAILED   yay fetches one AUR repo at a time"* ]] || fail "a broken file: $out"
[[ "$(cat "$CONF")" == "not json" ]] || fail "a broken file must stay"

echo "OK: run_all.sh yay tests passed"
