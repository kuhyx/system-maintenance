#!/bin/bash
# Tests for the PATH that run_all.sh gives its stages: /usr/local/bin comes
# before /usr/bin. Over ssh the PATH of the Yoga was /usr/bin:/bin:..., so
# 'pacman' was /usr/bin/pacman and the health check of pacman-yay-gui, which
# wants the wrapper in /usr/local/bin, failed (2026-12-23).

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

# The PATH that run_all.sh has after it is read with the PATH $1.
path_after() {
	PATH="$1" bash -c 'source "$1" && printf "%s" "$PATH"' _ "$SCRIPT_DIR/../run_all.sh"
}

want() {
	local got
	got=$(path_after "$2")
	[[ "$got" == "$3" ]] || fail "$1: from '$2' want '$3', got '$got'"
}

L="$HOME/.local/bin"
want "the PATH of an ssh call has no /usr/local/bin" \
	"/usr/bin:/bin:/usr/sbin:/sbin" "$L:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
want "/usr/local/bin after /usr/bin moves before it, once" \
	"/usr/bin:/usr/local/bin:/bin" "$L:/usr/local/bin:/usr/bin:/bin"
want "a PATH that is right stays as it is" \
	"/usr/local/sbin:/usr/local/bin:/usr/bin" "$L:/usr/local/sbin:/usr/local/bin:/usr/bin"
want "the .local/bin of the home stays first" \
	"$L:/usr/bin:/bin" "$L:/usr/local/bin:/usr/bin:/bin"

echo "ok: test_run_all_path.sh"
