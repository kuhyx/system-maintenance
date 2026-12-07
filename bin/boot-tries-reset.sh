#!/bin/bash
# Give a systemd-boot entry its boot tries back.
#
# 2026-12-07: kuhy boots linux-mainline (newest kernel) by default, with
# linux as the fallback. The entry starts as linux-mainline+3.conf: each
# boot uses up one try, a boot that gets all the way up marks the entry good
# (renamed to linux-mainline.conf), and after 3 failed boots systemd-boot
# moves it to the end of the menu, so linux boots instead.
# A good entry never gets tries again, so a later broken kernel update would
# have no fallback. A pacman hook runs this after every update of that
# kernel: the entry goes back to <name>+3.conf.
#
# Usage: boot-tries-reset.sh <entry name without .conf>
# Env:   BOOT_ENTRIES (default /boot/loader/entries), BOOT_TRIES (default 3)

set -euo pipefail

readonly DIR="${BOOT_ENTRIES:-/boot/loader/entries}"
readonly TRIES="${BOOT_TRIES:-3}"

main() {
	local name=${1:?usage: boot-tries-reset.sh <entry name>}
	local want="$DIR/$name+$TRIES.conf" found=()
	shopt -s nullglob
	found=("$DIR/$name.conf" "$DIR/$name"+*.conf)
	shopt -u nullglob
	# The plain name is listed even when it does not exist.
	[[ -e ${found[0]} ]] || found=("${found[@]:1}")
	if ((${#found[@]} == 0)); then
		echo "boot-tries-reset: no boot entry $name in $DIR; nothing to do"
		return 0
	fi
	if ((${#found[@]} > 1)); then
		echo "boot-tries-reset: several entries for $name in $DIR: ${found[*]##*/}; leaving them" >&2
		return 1
	fi
	[[ ${found[0]} == "$want" ]] && return 0
	mv -- "${found[0]}" "$want"
	echo "boot-tries-reset: ${found[0]##*/} -> ${want##*/} ($TRIES boot tries)"
}

main "$@"
