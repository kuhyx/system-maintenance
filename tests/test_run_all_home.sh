#!/bin/bash

# run_all.sh install: a new PC gets the layout of ~ before any installer
# runs. The real stage_install and the real home_tidy.py run against a
# scratch home with no ~/.zshenv, as the Yoga had on 2026-12-23, where the
# Flutter build of the stage then made ~/fvm.

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPO_DIR=$(cd -- "$SCRIPT_DIR/.." && pwd)

fail() {
	printf 'FAIL: %s\n' "$1" >&2
	exit 1
}

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
export HOME="$TMP_DIR/home" XDG_STATE_HOME="$TMP_DIR/state" RUN_ALL_SRC="$TMP_DIR/src"
mkdir -p "$HOME" "$RUN_ALL_SRC/system-maintenance"
cp -R "$REPO_DIR/bin" "$REPO_DIR"/home-tidy*.toml "$RUN_ALL_SRC/system-maintenance/"
# What xdg-user-dirs 0.20 wrote at the first login there.
mkdir -p "$HOME/.config" "$HOME/Projects"
# shellcheck disable=SC2016
printf 'XDG_%s_DIR="$HOME/%s"\n' DESKTOP "" DOWNLOAD Downloads DOCUMENTS Documents PROJECTS Projects >"$HOME/.config/user-dirs.dirs"
unset GOPATH FVM_CACHE_PATH

# shellcheck source=../run_all.sh
source "$REPO_DIR/run_all.sh"
set -e
part run_all_stages
# The stage with no repo to install: only its own first steps run.
setup_file() { :; }
step_lines=""
# shellcheck disable=SC2317  # stage_install calls it
step() {
	step_lines+="$1"$'\n'
	[[ "$1" == "home layout"* ]] || return 0
	if eval "$2" >/dev/null 2>&1; then say "  ok       $1"; elif ((DRY)); then say "  missing  $1"; else
		eval "$3" >/dev/null && say "  done     $1"
	fi
}

out="$(DRY=1 stage_install 2>&1)"
[[ "$out" == *"missing  home layout"* ]] || fail "a dry run on a PC with no layout: $out"
[[ ! -e "$HOME/.zshenv" ]] || fail "a dry run wrote ~/.zshenv"

DRY=0
stage_install >"$TMP_DIR/out" 2>&1 || fail "the stage: $(cat "$TMP_DIR/out")"
grep -q "done     home layout" "$TMP_DIR/out" || fail "the layout was not written: $(cat "$TMP_DIR/out")"
[[ "${step_lines%%$'\n'*}" == "home layout"* ]] || fail "the layout must be the first step: ${step_lines%%$'\n'*}"
# shellcheck disable=SC2016  # the two files keep the text $HOME, as written
grep -q '^export FVM_CACHE_PATH="\$HOME/sdk/fvm"$' "$HOME/.zshenv" || fail "no FVM_CACHE_PATH in .zshenv"
# The SDK the app repos build with (foss-audit), not the Google one.
# shellcheck disable=SC2016
grep -q '^export ANDROID_HOME="\$HOME/sdk/foss-android-sdk"$' "$HOME/.zshenv" || fail "ANDROID_HOME is not the foss SDK"
# shellcheck disable=SC2016
grep -q '^XDG_DESKTOP_DIR="\$HOME/inbox"$' "$HOME/.config/user-dirs.dirs" || fail "the desktop folder is not inbox"
# shellcheck disable=SC2016
grep -q '^XDG_PROJECTS_DIR="\$HOME/src"$' "$HOME/.config/user-dirs.dirs" || fail "the projects folder is not src"
# shellcheck disable=SC2016
! grep -q '"\$HOME/"$' "$HOME/.config/user-dirs.dirs" || fail "a folder is still the home itself"
# The installers of this same run must see it: no shell has read the file.
[[ "${FVM_CACHE_PATH:-}" == "$HOME/sdk/fvm" && "${GOPATH:-}" == "$HOME/sdk/go" ]] ||
	fail "the env of this run: FVM_CACHE_PATH=${FVM_CACHE_PATH:-} GOPATH=${GOPATH:-}"

stage_install >"$TMP_DIR/out" 2>&1
grep -q "ok       home layout" "$TMP_DIR/out" || fail "a second run: $(cat "$TMP_DIR/out")"

echo "OK: run_all.sh home layout tests passed"
