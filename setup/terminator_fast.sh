#!/bin/bash

# ============================================================================
# Build and install terminator-fast, the first Terminator window in under
# 100 ms. bin/terminator_fast.c says how it works. setup/repos.conf runs it.
#
#   setup/terminator_fast.sh          build it, or bring it up to date
#   setup/terminator_fast.sh check    passes when the installed one is current
# ============================================================================

set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly REPO
readonly BIN="${PREFIX:-$HOME/.local}/bin/terminator-fast"
readonly LIB="${PREFIX:-$HOME/.local}/lib/terminator-fast"
readonly SOURCES=("$REPO/bin/terminator_fast.c" "$REPO/setup/terminator_fast.sh")

[[ -x /usr/bin/terminator ]] || { echo "no Terminator on this PC: nothing to do" && exit 0; }

source_id() { cat "${SOURCES[@]}" | sha256sum | cut -d' ' -f1; }

check() {
	local bad=0
	[[ -x $BIN && $(cat "$LIB/source" 2>/dev/null) == "$(source_id)" ]] || { echo "$BIN is not built from this source" && bad=1; }
	cmp -s "$REPO/bin/terminator_fast.py" "$LIB/terminator_fast.py" || { echo "$LIB/terminator_fast.py differs from the repo" && bad=1; }
	# An update of the terminal widget can take a library away from the program.
	! ldd "$BIN" 2>/dev/null | grep "not found" || bad=1
	return "$bad"
}

if [[ ${1:-} == check ]]; then
	check
	exit
fi
check >/dev/null && exit 0
mkdir -p "$(dirname "$BIN")" "$LIB"
read -ra flags < <(pkg-config --cflags --libs vte-2.91 gtk+-3.0)
# -rdynamic: the Python half calls functions of the program itself.
gcc -O2 -Wall -Werror -fvisibility=hidden -rdynamic "-DTAKEOVER=\"$LIB/terminator_fast.py\"" \
	"$REPO/bin/terminator_fast.c" -o "$BIN.new" "${flags[@]}" -ldl
install -m 644 "$REPO/bin/terminator_fast.py" "$LIB/terminator_fast.py"
mv "$BIN.new" "$BIN"
source_id >"$LIB/source"
check
echo "$BIN is built"
