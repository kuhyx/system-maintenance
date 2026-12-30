#!/bin/bash
# Test for terminator-fast (bin/terminator_fast.c and .py) with the real
# Terminator and a real i3, in an Xvfb and a D-Bus session of their own.

set -euo pipefail

REPO_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)

if [[ -z ${TF_IN_XVFB:-} ]]; then
	for tool in terminator Xvfb i3 xdotool dbus-run-session gcc pkg-config; do
		command -v "$tool" >/dev/null || {
			echo "SKIP: no $tool"
			exit 0
		}
	done
	# Xvfb takes a free display itself: `xvfb-run -a` can give one to two runs.
	exec {display}< <(exec Xvfb -displayfd 1 -screen 0 1280x720x24 -nolisten tcp 2>/dev/null)
	xvfb=$!
	trap 'kill "$xvfb" 2>/dev/null || true' EXIT
	read -r -t 60 -u "$display" number || { echo "FAIL: Xvfb does not start" >&2 && exit 1; }
	env -i PATH="$PATH" LANG=C.UTF-8 TF_IN_XVFB=1 NO_AT_BRIDGE=1 GIO_USE_VFS=local DISPLAY=":$number" \
		dbus-run-session -- bash "$0"
	exit
fi

TMP_DIR=$(mktemp -d)
trap 'kill $(jobs -p) 2>/dev/null || true; pkill -f "^$TMP_DIR/" 2>/dev/null || true; rm -rf "$TMP_DIR"' EXIT
export HOME="$TMP_DIR" XDG_RUNTIME_DIR="$TMP_DIR" I3SOCK="$TMP_DIR/i3.sock" SHELL=/bin/bash
export XDG_CACHE_HOME="$TMP_DIR/cache" XDG_CONFIG_HOME="$TMP_DIR/config" PREFIX="$TMP_DIR/prefix"
LOOK="$XDG_CACHE_HOME/terminator-fast/look"
HALF="$PREFIX/lib/terminator-fast/terminator_fast.py"
touch "$HOME/.bashrc" "$HOME/.zshrc"
cd "$HOME"

fail() {
	printf 'FAIL: %s\n' "$1" >&2
	cat "$TMP_DIR"/err* >&2 || true
	exit 1
}

# until_true <what> <command...>: up to 15 s, the PC may be busy.
until_true() {
	local what=$1
	shift
	for _ in {1..150}; do
		"$@" >/dev/null 2>&1 && return 0
		sleep 0.1
	done
	fail "$what"
}

windows() { xdotool search --onlyvisible --class '^Terminator$' 2>/dev/null | wc -l; }
has_windows() { [[ $(windows) == "$1" ]]; }
start() { "$PREFIX/bin/terminator-fast" 2>>"$TMP_DIR/err" & }

has_keyboard() { [[ $(xdotool getactivewindow getwindowclassname) == Terminator ]]; }

# types <name>: the shell of the focused window writes the file <name>.
types() {
	# Half a line is a command too: `$0 >file` starts a shell in the shell.
	until_true "no window has the keyboard" has_keyboard
	sleep 0.2
	rm -f "$HOME/$1"
	for _ in {1..10}; do
		xdotool type "echo \$PPID \$TERM \$0 >$1"
		xdotool key Return
		for _ in {1..10}; do
			[[ -s $HOME/$1 ]] && return 0
			sleep 0.1
		done
	done
	fail "typing does not reach the shell ($1)"
}

# leave: end the shell of the focused window.
leave() {
	xdotool type "exit"
	xdotool key Return
}

ends() { ! kill -0 "$1"; }

"$REPO_DIR/setup/terminator_fast.sh" >/dev/null
"$REPO_DIR/setup/terminator_fast.sh" check || fail "check does not pass after the installer"

printf 'ipc-socket %s\nworkspace_layout tabbed\n' "$I3SOCK" >"$TMP_DIR/i3.conf"
i3 -c "$TMP_DIR/i3.conf" >"$TMP_DIR/i3.log" 2>&1 &
until_true "i3 does not start" i3-msg -t get_version

echo "- the first start ever: Terminator makes the window and the look is saved"
start
until_true "no look after the first start" test -s "$LOOK"
grep -q '^simple=true$' "$LOOK" || fail "the plain window is not simple"
types first
leave
until_true "the first Terminator does not end" ends $!

echo "- the next start: the shell runs before Terminator does, and survives it"
start
pid=$!
types second
read -r parent term _ <second
[[ $parent == "$pid" ]] || fail "the shell belongs to $parent, not to the program $pid"
[[ $term == "$(sed -n 's/^term=//p' "$LOOK")" ]] || fail "TERM is $term"
until_true "Terminator is not on D-Bus" sh -c 'dbus-send --session --print-reply \
	--dest=org.freedesktop.DBus / org.freedesktop.DBus.ListNames | grep -q net.tenshu.Terminator2'
types second
has_windows 1 || fail "$(windows) windows after the takeover"

echo "- with one running: a second window in the same process"
"$PREFIX/bin/terminator-fast" || fail "the request ended with $?"
until_true "no second window" has_windows 2
types third
[[ $(cut -d' ' -f1 third) == "$pid" ]] || fail "the second window is another process"
leave
until_true "the second window does not close" has_windows 1
leave
until_true "Terminator does not end after its last window" ends "$pid"
wait "$pid" || fail "Terminator ended with $?"

echo "- two starts at the same moment: two windows, and both live"
cp "$HALF" "$TMP_DIR/half.py"
# Both show their window before either of them is a Terminator.
sed 's/^main()$/__import__("time").sleep(2)\n&/' "$TMP_DIR/half.py" >"$HALF"
start
one=$!
start
two=$!
until_true "$(windows) windows after two starts" has_windows 2
sleep 4
cp "$TMP_DIR/half.py" "$HALF"
has_windows 2 || fail "$(windows) of the two windows are left"
types a
leave
until_true "neither of the two windows closes" has_windows 1
types b
leave
[[ $(cut -d' ' -f1 a b | sort) == "$(printf '%s\n' "$one" "$two" | sort)" ]] ||
	fail "a shell of $one and $two is gone: $(cat a b)"
until_true "one of the two does not end" ends "$one"
until_true "two of the two does not end" ends "$two"

echo "- a changed config: the old look is not used"
mkdir -p "$XDG_CONFIG_HOME/terminator"
printf '[global_config]\n[profiles]\n  [[default]]\n    login_shell = True\n' >"$XDG_CONFIG_HOME/terminator/config"
start
until_true "the look stays simple with a login shell" grep -q '^simple=false$' "$LOOK"
types c
[[ $(cut -d' ' -f3 c) == -* ]] || fail "no login shell, as the config asks: $(cat c)"
leave
until_true "it does not end with the changed config" ends $!
rm "$XDG_CONFIG_HOME/terminator/config"
start
until_true "the look does not come back" grep -q '^simple=true$' "$LOOK"
types c
leave
until_true "it does not end with the config gone" ends $!

# popup <command...>: a popup window, whose window id goes to $id.
popup() {
	"$PREFIX/bin/terminator-fast" --popup calc "A sum" 600x200 "$@" 2>>"$TMP_DIR/err" &
	pid=$!
	until_true "no popup" has_windows 1
	until_true "the popup has no keyboard" has_keyboard
	id=$(xdotool getactivewindow)
	[[ $(xdotool getwindowname "$id") == "A sum" ]] || fail "the popup is called $(xdotool getwindowname "$id")"
	[[ $(i3-msg -t get_tree) == *'"window_role":"calc"'* ]] || fail "the popup has no role"
}

echo "- a popup: its own command, no Python, and the keys for copy and paste"
popup bash
types p
[[ $(cut -d' ' -f1 p) == "$pid" ]] || fail "the command of the popup is not of $pid but: $(cat p)"
grep -q libpython "/proc/$pid/maps" && fail "the popup loads Python"
leave
until_true "the popup does not end with its command" ends "$pid"
wait "$pid" || fail "the popup ended with $?"
popup sh -c 'cat >pasted'
sleep 0.3
xdotool type "ab"
sleep 0.3
xdotool mousemove --window "$id" 8 10 click --repeat 2 --delay 50 1
xdotool key ctrl+shift+c ctrl+shift+v Return
until_true "copy and paste give: $(cat pasted)" grep -qx abab pasted
i3-msg kill >/dev/null
until_true "the popup does not close" ends "$pid"

echo "- a popup with no look: the real Terminator shows the same"
mv "$LOOK" "$TMP_DIR/look"
popup bash
types p
leave
until_true "the real popup does not end" ends "$pid"
mv "$TMP_DIR/look" "$LOOK"

echo "- the takeover fails, early or late: the window goes on as a plain one"
cp "$LOOK" "$TMP_DIR/look"
for broken in 's/^main()$/raise SystemExit(3)/' 's/^main()$/main(/' \
	's/self: Any, \*\*kwargs: Any) -> Any:/&\n        raise RuntimeError("test")/' \
	's/terminal = terminal_module.Terminal()/raise RuntimeError("test")/' \
	's/terminal.pid = lib.tf_pid()/raise RuntimeError("test")/'; do
	sed "$broken" "$TMP_DIR/half.py" >"$HALF"
	cmp -s "$HALF" "$TMP_DIR/half.py" && fail "the test did not break anything: $broken"
	cp "$TMP_DIR/look" "$LOOK"
	start
	pid=$!
	types d
	sleep 2
	types d
	[[ $(cut -d' ' -f1 d) == "$pid" ]] || fail "the shell is not of $pid but: $(cat d): $broken"
	leave
	until_true "the plain window does not end: $broken" ends "$pid"
done

echo "- no takeover and no look: the real Terminator starts"
echo 'raise SystemExit(3)' >"$HALF"
rm -f "$LOOK"
start
until_true "no window with a broken half and no look" has_windows 1
types e
leave
until_true "it does not end" ends $!
cp "$TMP_DIR/half.py" "$HALF"

echo "- arguments go to the real Terminator"
[[ $("$PREFIX/bin/terminator-fast" --version) == [Tt]erminator\ [0-9]* ]] || fail "--version does not answer"

echo "PASS"
