#!/bin/bash
# Test for setup/fast_apps.sh and its two libraries (bin/keepassxc_fast.cpp, and
# bin/icon_memory.c with bin/window_first.c) with the real KeePassXC, PCManFM,
# Thunar, Evince and i3, in an Xvfb, a D-Bus session and a home of their own.

set -euo pipefail

REPO_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)

if [[ -z ${FA_IN_XVFB:-} ]]; then
	for tool in keepassxc pcmanfm thunar evince magick Xvfb i3 xdotool identify import exo-open dbus-run-session gcc g++ pkg-config pacman; do
		command -v "$tool" >/dev/null || {
			echo "SKIP: no $tool"
			exit 0
		}
	done
	# The home comes before the bus, and the bus starts no service: nothing may
	# reach the real home.
	TMP_DIR=$(mktemp -d)
	mkdir -m 700 "$TMP_DIR/run"
	cat >"$TMP_DIR/bus.conf" <<-'XML'
		<busconfig>
		  <type>session</type>
		  <listen>unix:tmpdir=/tmp</listen>
		  <policy context="default">
		    <allow send_destination="*" eavesdrop="true"/>
		    <allow eavesdrop="true"/>
		    <allow own="*"/>
		  </policy>
		</busconfig>
	XML
	exec {display}< <(exec Xvfb -displayfd 1 -screen 0 1280x900x24 -nolisten tcp 2>/dev/null)
	xvfb=$!
	trap 'kill "$xvfb" 2>/dev/null || true; rm -rf "$TMP_DIR"' EXIT
	read -r -t 60 -u "$display" number || { echo "FAIL: Xvfb does not start" >&2 && exit 1; }
	env -i PATH="$PATH" LANG=C.UTF-8 USER="fast-apps-test-$$" FA_IN_XVFB=1 NO_AT_BRIDGE=1 GIO_USE_VFS=local \
		DISPLAY=":$number" HOME="$TMP_DIR" TMPDIR="$TMP_DIR" XDG_RUNTIME_DIR="$TMP_DIR/run" \
		dbus-run-session --config-file "$TMP_DIR/bus.conf" -- bash "$0"
	exit
fi

TMP_DIR=$HOME
trap 'kill -9 $(jobs -p) 2>/dev/null || true' EXIT
export I3SOCK="$TMP_DIR/i3.sock" PREFIX="$HOME/.local"
INI="$HOME/.config/keepassxc/keepassxc.ini"
mkdir -p "${INI%/*}"
cd "$HOME"

fail() {
	printf 'FAIL: %s\n' "$1" >&2
	cat "$TMP_DIR"/err* >&2 || true
	exit 1
}

# until_true <what> <command...>: up to 20 s, the PC may be busy.
until_true() {
	local what=$1
	shift
	for _ in {1..400}; do
		"$@" >/dev/null 2>&1 && return 0
		sleep 0.05
	done
	fail "$what"
}

windows() { xdotool search --onlyvisible --class "^$1\$" 2>/dev/null || true; }
has_window() { [[ -n $(windows "$1") ]]; }
no_window() { [[ -z $(windows "$1") ]]; }
has_keyboard() { [[ $(xdotool getactivewindow getwindowclassname) == "$1" ]]; }
title_is() { [[ $(xdotool getactivewindow getwindowname) == "$1" ]]; }

# leave: end the program that was started last. Only its own PID: another
# KeePassXC of this PC may be a real one.
leave() {
	kill -9 "$pid"
	wait "$pid" 2>/dev/null || true
	until_true "a window is left behind" no_window "$1"
	rm -f "$TMP_DIR"/keepassxc-*.{lock,socket}
}

"$REPO_DIR/setup/fast_apps.sh" >/dev/null
"$REPO_DIR/setup/fast_apps.sh" check || fail "check does not pass after the installer"
echo "[Desktop Entry]" >"$PREFIX/share/applications/pcmanfm.desktop"
! "$REPO_DIR/setup/fast_apps.sh" check >/dev/null || fail "check does not see a changed menu entry"
"$REPO_DIR/setup/fast_apps.sh" >/dev/null
"$REPO_DIR/setup/fast_apps.sh" check || fail "the installer does not repair a menu entry"

printf 'ipc-socket %s\n' "$I3SOCK" >"$TMP_DIR/i3.conf"
i3 -c "$TMP_DIR/i3.conf" >"$TMP_DIR/i3.log" 2>&1 &
until_true "i3 does not start" i3-msg -t get_version

keepassxc_start() { "$PREFIX/bin/keepassxc" "$@" 2>>"$TMP_DIR/err" & pid=$!; }

settings() { printf '[General]\nConfigVersion=2\nUpdateCheckMessageShown=true\n%s\n' "$1" >"$INI"; }

printf 'pass1234\npass1234\n' | keepassxc-cli db-create -p "$HOME/d.kdbx" >/dev/null 2>&1

# The first round has fewer settings: then KeePassXC makes its window earlier.
for round in first second third; do
	echo "- KeePassXC, $round start: a password typed into the empty window opens the database"
	[[ $round == first ]] || settings ""
	keepassxc_start "$HOME/d.kdbx"
	until_true "KeePassXC gets no keyboard" has_keyboard KeePassXC
	early=$(windows KeePassXC)
	xdotool type --delay 4 pass1234
	xdotool key Return
	until_true "the password did not arrive: $(xdotool getactivewindow getwindowname)" title_is "d.kdbx - KeePassXC"
	[[ $(windows KeePassXC) == "$early" ]] || fail "KeePassXC made another window than the early one"
	leave KeePassXC
done

echo "- KeePassXC with no database: the same one window"
keepassxc_start
until_true "KeePassXC gets no keyboard" has_keyboard KeePassXC
early=$(windows KeePassXC)
sleep 2
[[ $(windows KeePassXC) == "$early" ]] || fail "KeePassXC made another window than the early one"
leave KeePassXC

echo "- KeePassXC that starts minimized: no window stays"
settings $'[GUI]\nMinimizeOnStartup=true\nMinimizeToTray=true\nShowTrayIcon=true'
keepassxc_start
sleep 3
until_true "the early window stays" no_window KeePassXC
kill -0 "$pid" || fail "KeePassXC ended"
leave KeePassXC

echo "- an option for no window: none opens"
[[ $("$PREFIX/bin/keepassxc" --version) == KeePassXC* ]] || fail "--version does not work"

echo "- PCManFM: the second start shows the same picture from the icon memory"
mkdir -p "$HOME/folder/inside"
touch "$HOME/folder/"{a.txt,b.pdf,c.mp3,d.zip}
memory="$HOME/.cache/icon-memory"
# pixels <name>: a checksum of what the picture shows.
pixels() { identify -format '%#' "$TMP_DIR/$1.png"; }

# picture <name> <class> <command...>: start it, and save the window once it is still.
picture() {
	local name=$1 class=$2 last="" now
	shift 2
	"$@" 2>>"$TMP_DIR/err" &
	pid=$!
	until_true "$class does not open" has_window "$class"
	early=$(windows "$class")
	for _ in {1..40}; do
		sleep 0.5
		import -window "$(windows "$class" | head -1)" "$TMP_DIR/$name.png"
		now=$(pixels "$name")
		[[ $now != "$last" ]] || break
		last=$now
	done
	[[ $(windows "$class") == "$early" ]] || fail "$class made another window than the early one"
	until_true "$class does not get the keyboard" has_keyboard "$class"
	leave "$class"
}
picture plain Pcmanfm /usr/bin/pcmanfm "$HOME/folder"
[[ ! -e $memory ]] || fail "the plain PCManFM writes to the icon memory"
picture first Pcmanfm "$PREFIX/bin/pcmanfm" "$HOME/folder"
count=$(find "$memory" -type f ! -name window-color | wc -l)
((count > 5)) || fail "only $count icons in the memory"
picture second Pcmanfm "$PREFIX/bin/pcmanfm" "$HOME/folder"
for name in first second; do
	[[ $(pixels "$name") == "$(pixels plain)" ]] ||
		fail "the $name start looks different"
done

echo "- a damaged file in the memory is made again"
for file in "$memory"/*; do head -c 50 "$file" >"$file.x" && mv "$file.x" "$file"; done
picture third Pcmanfm "$PREFIX/bin/pcmanfm" "$HOME/folder"
[[ $(pixels third) == "$(pixels plain)" ]] || fail "damaged files change the picture"

echo "- the window of PCManFM is there before its content"
# Its settings are a pipe here, so it stops before it builds the content.
settings_file="$HOME/.config/pcmanfm/default/pcmanfm.conf"
mkdir -p "${settings_file%/*}"
rm -f "$settings_file"
mkfifo "$settings_file"
printf 'rgb(10,200,30)' >"$memory/window-color"
"$PREFIX/bin/pcmanfm" "$HOME/folder" 2>>"$TMP_DIR/err" &
pid=$!
until_true "PCManFM opens no early window" has_window Pcmanfm
early=$(windows Pcmanfm)
import -window "$early" "$TMP_DIR/early.png"
shown=$(identify -format '%k %[fx:round(255*u.p{9,9}.g)]' "$TMP_DIR/early.png")
[[ $shown == "1 200" ]] || fail "the early window is not empty, or it has another color: $shown"
: >"$settings_file"
until_true "PCManFM does not fill its window" title_is folder
[[ $(windows Pcmanfm) == "$early" ]] || fail "PCManFM made another window than the early one"
until_true "PCManFM forgets the color of its window" grep -q "rgb(255,255,255)" "$memory/window-color"
leave Pcmanfm
rm "$settings_file"

echo "- PCManFM with a file, an option or a second folder start opens no early window"
rm "$memory/window-color"
"$PREFIX/bin/pcmanfm" --help | grep -q pcmanfm || fail "--help does not work"
"$PREFIX/bin/pcmanfm" "$HOME/folder/none" 2>>"$TMP_DIR/err" &
pid=$!
until_true "PCManFM does not say that there is no such folder" has_window Pcmanfm
# The early window has the name PCManFM; the message has another one.
names=$(for window in $(windows Pcmanfm); do xdotool getwindowname "$window"; done)
[[ $names != *PCManFM* ]] || fail "a name that is no folder opens an early window: $names"
leave Pcmanfm
"$PREFIX/bin/pcmanfm" "$HOME/folder" 2>>"$TMP_DIR/err" &
pid=$!
until_true "PCManFM does not open" title_is folder
"$PREFIX/bin/pcmanfm" "$HOME/folder/inside" 2>>"$TMP_DIR/err" || fail "a second start fails"
until_true "the running PCManFM does not open the second folder" title_is inside
until_true "the second start leaves an empty window" eval '(($(windows Pcmanfm | wc -l) <= 2))'
leave Pcmanfm

echo "- Thunar and Evince: an early window, and then the same picture as without it"
magick -size 300x400 xc:white -fill red -draw "rectangle 50,50 200,150" "$HOME/a.pdf"
# same <name> <class> <program> [argument]: the plain start, and two quick ones.
same() {
	local name=$1 class=$2 program=$3 kind
	shift 3
	# The first start of a program can look different: it has no settings yet.
	picture "$name-zero" "$class" "/usr/bin/$program" "$@"
	picture "$name-plain" "$class" "/usr/bin/$program" "$@"
	for kind in first second; do
		picture "$name-$kind" "$class" "$PREFIX/bin/$program" "$@"
		[[ $(pixels "$name-$kind") == "$(pixels "$name-plain")" ]] ||
			fail "$program looks different with the early window: $name, $kind start"
	done
}
same folder Thunar thunar "$HOME/folder"
same document Evince evince "$HOME/a.pdf"
same recent Evince evince

echo "- the windows of Thunar and Evince are there before their content"
# is_empty <window>: it shows one color, the green one that is remembered here.
is_empty() {
	import -window "$1" "$TMP_DIR/early.png"
	[[ $(identify -format '%k %[fx:round(255*u.p{9,9}.g)]' "$TMP_DIR/early.png") == "1 200" ]]
}
# before <class> <title> <program> [argument]: the settings for fonts are a pipe
# here, so the program stops before it builds the content.
before() {
	local class=$1 title=$2 program=$3
	shift 3
	rm -f "$HOME/fonts"
	mkfifo "$HOME/fonts"
	printf 'rgb(10,200,30)' >"$memory/window-color"
	FONTCONFIG_FILE="$HOME/fonts" "$PREFIX/bin/$program" "$@" 2>>"$TMP_DIR/err" &
	pid=$!
	until_true "$program opens no early window" has_window "$class"
	early=$(windows "$class")
	until_true "the early window of $program is not empty, or it has another color" is_empty "$early"
	# The program waits at the pipe and gets its answer there. Later it finds a file.
	cp /etc/fonts/fonts.conf "$HOME/fonts.file"
	{
		mv -f "$HOME/fonts.file" "$HOME/fonts"
		cat /etc/fonts/fonts.conf
	} >"$HOME/fonts"
	until_true "$program does not fill its window" title_is "$title"
	[[ $(windows "$class") == "$early" ]] || fail "$program made another window than the early one"
	leave "$class"
}
before Thunar "folder - Thunar" thunar "$HOME/folder"
before Evince "a.pdf — a" evince "$HOME/a.pdf"

echo "- Thunar that the bus starts for a browser: an early window, then the folder"
service="$PREFIX/share/dbus-1/services/org.xfce.Thunar.FileManager1.service"
! grep -q Systemd "$service" || fail "the bus would start the plain Thunar of systemd"
read -ra words < <(sed -n 's/^Exec=//p' "$service")
"${words[@]}" 2>>"$TMP_DIR/err" &
pid=$!
until_true "Thunar opens no early window" has_window Thunar
early=$(windows Thunar)
until_true "Thunar does not take the folder" gdbus call --session -d org.freedesktop.FileManager1 \
	-o /org/freedesktop/FileManager1 -m org.freedesktop.FileManager1.ShowFolders "['file://$HOME/folder']" ""
until_true "Thunar does not show the folder" title_is "folder - Thunar"
[[ $(windows Thunar) == "$early" ]] || fail "Thunar made another window than the early one"
leave Thunar

echo "- Evince with an option opens no early window"
[[ $("$PREFIX/bin/evince" --version) == *"Document Viewer"* ]] || fail "--version does not work"

echo "- another program that opens a folder gets the quick start"
# This one is last: exo-open shows a message when its PCManFM is killed.
mkdir -p "$HOME/.config/xfce4"
echo "FileManager=pcmanfm" >"$HOME/.config/xfce4/helpers.rc"
rm -r "$memory"
exo-open --launch FileManager "$HOME/folder" 2>>"$TMP_DIR/err"
until_true "PCManFM does not open" has_window Pcmanfm
until_true "exo-open starts the plain PCManFM" test -d "$memory"
pid=$(xdotool getwindowpid "$(windows Pcmanfm | head -1)")
leave Pcmanfm

echo "PASS: KeePassXC, PCManFM, Thunar and Evince start fast and work as before"
