#!/bin/bash

# ============================================================================
# KeePassXC, PCManFM, Thunar and Evince open in under 100 ms, with nothing kept
# in RAM.
# Each gets a small library that changes how it starts: bin/keepassxc_fast.cpp,
# bin/icon_memory.c and bin/window_first.c say how. The programs of the packages
# stay unchanged: ~/.local/bin/<program> starts them with the library, and so do
# the menu and a folder that another program opens. setup/repos.conf runs it.
#
#   setup/fast_apps.sh          build it, or bring it up to date
#   setup/fast_apps.sh check    passes when the installed one is current
# ============================================================================

set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly REPO
readonly PREFIX="${PREFIX:-$HOME/.local}"
readonly LIB="$PREFIX/lib/fast-apps"

# <program> <source> <library>
readonly APPS=(
	"keepassxc keepassxc_fast.cpp keepassxc.so"
	"pcmanfm icon_memory.c pcmanfm.so"
	"thunar icon_memory.c thunar.so"
	"evince icon_memory.c evince.so"
)

# A library is built for one version of the program and its toolkit: after an
# update it is built again.
source_id() {
	cat "$REPO/bin/$2" "$REPO/setup/fast_apps.sh"
	[[ $2 != icon_memory.c ]] || cat "$REPO/bin/window_first.c"
	case $1 in
	keepassxc) pacman -Q keepassxc qt6-base ;;
	*) pacman -Q gdk-pixbuf2 gtk3 ;;
	esac
}

# wrapper <program> <library>: it leaves out a library that is gone, so the
# program always starts.
wrapper() {
	echo "#!/bin/sh"
	echo "# From system-maintenance/setup/fast_apps.sh."
	[[ $1 == keepassxc ]] || echo "export ICON_MEMORY_DIR=\"\${XDG_CACHE_HOME:-\$HOME/.cache}/icon-memory\""
	echo "[ -r \"$LIB/$2\" ] && export LD_PRELOAD=\"$LIB/$2\${LD_PRELOAD:+:\$LD_PRELOAD}\""
	echo "exec /usr/bin/$1 \"\$@\""
}

# <program> <file>: the files through which other programs start it.
# ~/.local/bin is not in the PATH of i3, so each of them needs the full name.
readonly STARTERS=(
	"keepassxc applications/org.keepassxc.KeePassXC.desktop"
	"pcmanfm applications/pcmanfm.desktop"
	"pcmanfm xfce4/helpers/pcmanfm.desktop"
	"thunar applications/thunar.desktop"
	"thunar xfce4/helpers/thunar.desktop"
	"thunar dbus-1/services/org.xfce.Thunar.FileManager1.service"
	"evince applications/org.gnome.Evince.desktop"
)

# starters <program>: those of them that this PC has.
starters() {
	local line name file
	for line in "${STARTERS[@]}"; do
		read -r name file <<<"$line"
		[[ $name != "$1" || ! -r /usr/share/$file ]] || echo "$file"
	done
}

# starter <program> <file>: the file of the package, with the full name in it.
# The bus starts Thunar when a browser wants to show a folder: that start opens a
# window for sure, and it does not go through the systemd unit of the package.
starter() {
	sed -E -e "s#^Exec=/usr/bin/Thunar #Exec=/usr/bin/env FAST_APPS_WINDOW=1 $PREFIX/bin/thunar #" \
		-e "/^SystemdService=/d" -e "s#^(Exec|TryExec|X-XFCE-Binaries)=$1\\b#\\1=$PREFIX/bin/$1#" "/usr/share/$2"
}

check_one() {
	local bad=0 file
	[[ -r $LIB/$3 && $(cat "$LIB/$3.source" 2>/dev/null) == "$(source_id "$1" "$2" | sha256sum | cut -d' ' -f1)" ]] ||
		{ echo "$LIB/$3 is not built from this source" && bad=1; }
	[[ -x $PREFIX/bin/$1 && $(cat "$PREFIX/bin/$1") == "$(wrapper "$1" "$3")" ]] ||
		{ echo "$PREFIX/bin/$1 differs from the repo" && bad=1; }
	for file in $(starters "$1"); do
		cmp -s <(starter "$1" "$file") "$PREFIX/share/$file" ||
			{ echo "$PREFIX/share/$file differs from the repo" && bad=1; }
	done
	return "$bad"
}

build_one() {
	mkdir -p "$LIB" "$PREFIX/bin"
	local flags file
	case $2 in
	*.cpp)
		read -ra flags < <(pkg-config --cflags --libs Qt6Widgets xcb)
		g++ -O2 -Wall -Wextra -Werror -shared -fPIC "$REPO/bin/$2" -o "$LIB/$3.new" "${flags[@]}"
		;;
	*)
		read -ra flags < <(pkg-config --cflags --libs gtk+-3.0 gdk-x11-3.0 x11 xi)
		gcc -std=gnu17 -O2 -Wall -Werror -shared -fPIC "$REPO/bin/$2" "$REPO/bin/window_first.c" -o "$LIB/$3.new" "${flags[@]}" -ldl
		;;
	esac
	mv "$LIB/$3.new" "$LIB/$3"
	wrapper "$1" "$3" >"$PREFIX/bin/$1.new"
	chmod 755 "$PREFIX/bin/$1.new"
	mv "$PREFIX/bin/$1.new" "$PREFIX/bin/$1"
	for file in $(starters "$1"); do
		mkdir -p "$PREFIX/share/${file%/*}"
		starter "$1" "$file" >"$PREFIX/share/$file"
		[[ $file != dbus-1/* ]] || gdbus call --session -d org.freedesktop.DBus -o /org/freedesktop/DBus \
			-m org.freedesktop.DBus.ReloadConfig >/dev/null || echo "the next login uses $file"
	done
	source_id "$1" "$2" | sha256sum | cut -d' ' -f1 >"$LIB/$3.source"
	echo "$PREFIX/bin/$1 is ready"
}

bad=0
for app in "${APPS[@]}"; do
	read -r name source library <<<"$app"
	[[ -x /usr/bin/$name ]] || continue
	if [[ ${1:-} == check ]]; then
		check_one "$name" "$source" "$library" || bad=1
	elif ! check_one "$name" "$source" "$library" >/dev/null; then
		build_one "$name" "$source" "$library"
		check_one "$name" "$source" "$library"
	fi
done
exit "$bad"
