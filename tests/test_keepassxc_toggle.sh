#!/bin/bash
# Test for bin/keepassxc_key.sh and keepassxc_toggle.py with a real i3 in an Xvfb that has two
# screens, like the main PC: a 4K one on the left and a smaller right one.
# Small Tk windows stand in for mpv and KeePassXC.

set -euo pipefail

REPO_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)

if [[ -z ${KPX_IN_XVFB:-} ]]; then
	for tool in Xvfb i3 jq xdotool; do
		command -v "$tool" >/dev/null || {
			echo "SKIP: no $tool"
			exit 0
		}
	done
	export KPX_IN_XVFB=1
	exec xvfb-run -a -s "-screen 0 6400x2160x24" bash "$0"
fi

TMP_DIR=$(mktemp -d)
trap 'kill $(jobs -p) 2>/dev/null || true; rm -rf "$TMP_DIR"' EXIT
export XDG_RUNTIME_DIR="$TMP_DIR" I3SOCK="$TMP_DIR/i3.sock" PATH="$TMP_DIR/bin:$PATH"
# No quick start and no lock file of the real KeePassXC.
export HOME="$TMP_DIR" TMPDIR="$TMP_DIR"
mkdir "$TMP_DIR/bin"

fail() {
	printf 'FAIL: %s\n' "$1" >&2
	exit 1
}

cat >"$TMP_DIR/win.py" <<'PY'
import sys, tkinter
root = tkinter.Tk()
root.withdraw()
# Tk() itself would write the class as "Keepassxc".
window = tkinter.Toplevel(root, class_=sys.argv[1])
window.title(sys.argv[1])
window.geometry("400x300")
root.mainloop()
PY
printf '#!/bin/sh\nexec /usr/bin/python3 %s KeePassXC\n' "$TMP_DIR/win.py" >"$TMP_DIR/bin/keepassxc"
printf '#!/bin/sh\necho "$*" >>%s\n' "$TMP_DIR/notes" >"$TMP_DIR/bin/notify-send"
chmod +x "$TMP_DIR/bin/"*

cat >"$TMP_DIR/config" <<CONF
fake-outputs 3840x2160+0+0P,2560x1440+3840+0
ipc-socket $I3SOCK
workspace 1 output fake-0
workspace 2 output fake-1
assign [class="^KeePassXC$"] output nonprimary
for_window [class="^KeePassXC$"] floating enable, exec --no-startup-id "$REPO_DIR/bin/keepassxc_toggle.py place"
CONF
i3 -c "$TMP_DIR/config" >"$TMP_DIR/i3.log" 2>&1 &

toggle() { "$REPO_DIR/bin/keepassxc_key.sh"; }

# of <class>: "<workspace> <full screen> <floating> <focused>" of its window.
of() {
	i3-msg -t get_tree | jq -r --arg class "$1" '.. | objects | select(.type? == "workspace") | .name as $ws
		| .. | objects | select((.window_properties?.class? // "" | ascii_downcase) == $class)
		| "\($ws) \(.fullscreen_mode) \(.floating) \(.focused)"'
}

# is <class> <what of prints> <why>
is() {
	local i got=
	for ((i = 0; i < 60; i++)); do
		got="$(of "$1")"
		[[ "$got" != "$2" ]] || return 0
		sleep 0.1
	done
	fail "$3: $1 is at '$got', not '$2'"
}

for ((i = 0; i < 50; i++)); do
	if i3-msg -t get_version >/dev/null 2>&1; then break; fi
	sleep 0.1
done
i3-msg 'workspace 1' >/dev/null

# mpv [workspace]: a film in full screen there.
mpv() {
	i3-msg "workspace $1" >/dev/null
	/usr/bin/python3 "$TMP_DIR/win.py" mpv &
	is mpv "$1 0 auto_off true" "a film opens"
	i3-msg '[class="(?i)mpv"] fullscreen enable' >/dev/null
}

mpv 1
toggle
is keepassxc "2 0 user_on true" "the first press opens it on the right, with the focus"
is mpv "1 1 auto_off false" "the film must stay in full screen"
toggle
is keepassxc "__i3_scratch 0 user_on false" "the second press hides it"
is mpv "1 1 auto_off true" "the film gets the focus back"
toggle
is keepassxc "2 0 user_on true" "the third press shows it again"
is mpv "1 1 auto_off false" "the film must stay in full screen again"
toggle

i3-msg '[class="(?i)mpv"] fullscreen disable, move container to workspace 2, fullscreen enable, focus' >/dev/null
is mpv "2 1 auto_off true" "the film moves to the right"
toggle
is keepassxc "1 0 user_on true" "a film on the right sends it to the left"
is mpv "2 1 auto_off false" "a film on the right stays in full screen"

# The film goes over the window: a press moves it out, it does not hide it.
i3-msg '[class="(?i)keepassxc"] move container to workspace 2' >/dev/null
toggle
is keepassxc "1 0 user_on true" "a window behind the film comes out"
toggle

i3-msg '[class="(?i)mpv"] fullscreen enable global' >/dev/null
toggle
is keepassxc "__i3_scratch 0 user_on false" "a film on every screen: it stays hidden"
grep -q 'Fullscreen' "$TMP_DIR/notes" || fail "it must say why nothing opens"

# With no film the key starts it itself, and the focus still comes back.
i3-msg '[class="(?i)keepassxc"] kill' >/dev/null
i3-msg '[class="(?i)mpv"] kill' >/dev/null
is mpv "" "the film closes"
is keepassxc "" "KeePassXC closes"
i3-msg 'workspace 1' >/dev/null
/usr/bin/python3 "$TMP_DIR/win.py" editor &
is editor "1 0 auto_off true" "an editor opens"
toggle
is keepassxc "2 0 user_on true" "the key starts it on the right, with the focus"
[[ ! -e $TMP_DIR/keepassxc-toggle-tree ]] || fail "the saved tree is left behind"
toggle
is editor "1 0 auto_off true" "the editor gets the focus back"

# A lock file of a program that is gone, or that is another one, stops nothing.
i3-msg '[class="(?i)keepassxc"] kill' >/dev/null
is keepassxc "" "KeePassXC closes again"
echo $$ >"$TMP_DIR/keepassxc-${USER:-$(id -un)}.lock"
toggle
is keepassxc "2 0 user_on true" "an old lock file: the key still starts it"

echo "PASS: KeePassXC opens beside the film and hides again"
