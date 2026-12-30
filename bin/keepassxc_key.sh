#!/bin/sh
# The key $mod+p. With no KeePassXC running this starts it at once, before any
# Python: that alone took 30-50 of the 100 ms that a start may take. Everything
# else is bin/keepassxc_toggle.py: show, hide, and the place of a new window.

here=$(dirname "$(readlink -f "$0")")

# KeePassXC writes its PID in the first line of this file.
lock="${TMPDIR:-/tmp}/keepassxc-${USER:-$(id -un)}.lock"
pid=""
name=""
[ -r "$lock" ] && read -r pid <"$lock"
[ -n "$pid" ] && [ -r "/proc/$pid/comm" ] && read -r name <"/proc/$pid/comm"
[ "$name" = keepassxc ] && exec "$here/keepassxc_toggle.py" toggle

# A film can cover every screen: then the script decides.
tree="${XDG_RUNTIME_DIR:-/tmp}/keepassxc-toggle-tree"
i3-msg -t get_tree >"$tree"
if grep -qi -e '"class":"mpv"' -e '"class":"keepassxc"' "$tree"; then
	rm -f "$tree"
	exec "$here/keepassxc_toggle.py" toggle
fi
fast="$HOME/.local/bin/keepassxc"
[ -x "$fast" ] || fast=keepassxc
"$fast" >/dev/null 2>&1 &
exec "$here/keepassxc_toggle.py" remember
