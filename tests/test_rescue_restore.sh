#!/bin/bash
# Tests for rescue/restore.sh (runs from the SystemRescue stick).
#
# 2026-12-07: before the first boot into linux-mainline + mesa-git, kuhy
# asked for a restore script on the rescue stick. It must make linux the
# default (with no boot tries left over), put back the repo Mesa when
# mesa-git is installed, and leave a system without mesa-git alone. Runs on
# a fake sysroot with stubs for mount, fsck and arch-chroot.

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
TARGET="$SCRIPT_DIR/../rescue/restore.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

fail() {
	printf 'FAIL: %s\n' "$1" >&2
	exit 1
}

STUB="$TMP/stub"
mkdir -p "$STUB"
# findmnt: everything counts as mounted (no fsck, no mount), / is something else.
printf '#!/bin/bash\n[[ $* == "-no SOURCE /" ]] && echo /dev/other\nexit 0\n' >"$STUB/findmnt"
for c in e2fsck fsck.vfat mount chattr lsblk; do
	# shellcheck disable=SC2016 # expands in the stub
	printf '#!/bin/bash\necho %s "$@" >>"$EVENTS"\n' "$c" >"$STUB/$c"
done
# arch-chroot: log the command; pacman -U "installs" by marking repo mesa.
cat >"$STUB/chroot" <<'EOF'
#!/bin/bash
root=$1; shift
echo "chroot $*" >>"$EVENTS"
[[ ${CHROOT_FAIL:-} == "$2" ]] && exit 1
if [[ $1 == pacman && $2 == -Rdd ]]; then
	for p in "${@:4}"; do rm -rf "$root/var/lib/pacman/local/$p-"[0-9]*; done
fi
exit 0
EOF
chmod +x "$STUB"/*

M="$TMP/mnt"
setup() { # $1 = linux entry suffix ("" or +0-3 ...), rest = installed -git packages
	rm -rf "$M" "${TMP:?}/usb" "${TMP:?}/dev" && : >"$TMP/events"
	mkdir -p "$M/boot/loader/entries" "$M/boot/EFI/BOOT" "$M/var/lib/pacman/local/linux-7.3.8.arch1-1" \
		"$M/usr/lib/modules/7.3.8-arch1-1" "$M/var/log" "$TMP/usb/kuhy-rescue/good-mesa" "$TMP/dev" "$TMP/efivars"
	for f in vmlinuz-linux initramfs-linux.img initramfs-linux-fallback.img EFI/BOOT/BOOTX64.EFI; do
		echo x >"$M/boot/$f"
	done
	echo x >"$M/usr/lib/modules/7.3.8-arch1-1/vmlinuz"
	echo "title linux" >"$M/boot/loader/entries/2025-01-11_22-21-46_linux$1.conf"
	echo "title mainline" >"$M/boot/loader/entries/linux-mainline+0-3.conf"
	printf 'timeout 3\ndefault linux-mainline.conf\n' >"$M/boot/loader/loader.conf"
	shift
	local p
	for p in "$@"; do mkdir -p "$M/var/lib/pacman/local/$p-26.0_devel-1"; done
	echo pkg >"$TMP/usb/kuhy-rescue/good-mesa/mesa-1_26.3.1-3-x86_64.pkg.tar.zst"
	: >"$TMP/dev/root" && : >"$TMP/dev/esp"
}
run() {
	EVENTS="$TMP/events" PATH="$STUB:$PATH" MNT="$M" RS_ROOT_PART="$TMP/dev/root" RS_ESP_PART="$TMP/dev/esp" \
		RS_EFIVARS="$TMP/efivars" RS_USB="$TMP/usb" RS_CHROOT="$STUB/chroot" \
		bash "$TARGET" "$@" >"$TMP/out" 2>&1
}

# --- linux entry with used-up tries, mesa-git + lib32-mesa-git installed.
setup +0-3 mesa-git lib32-mesa-git
run repair || fail "repair must exit 0: $(cat "$TMP/out")"
[[ -e $M/boot/loader/entries/2025-01-11_22-21-46_linux.conf ]] || fail "linux entry without boot tries"
compgen -G "$M/boot/loader/entries/2025-01-11_22-21-46_linux+*" >/dev/null && fail "no +N linux entry left"
[[ -e $M/boot/loader/entries/linux-mainline+0-3.conf ]] || fail "mainline stays in the menu"
[[ $(grep -c '^default' "$M/boot/loader/loader.conf") == 1 ]] || fail "exactly one default line"
grep -qx 'default 2025-01-11_22-21-46_linux.conf' "$M/boot/loader/loader.conf" || fail "default is linux"
grep -qx 'timeout 3' "$M/boot/loader/loader.conf" || fail "rest of loader.conf kept"
grep -q 'chroot pacman -Rdd --noconfirm mesa-git lib32-mesa-git' "$TMP/events" ||
	fail "both -git packages removed: $(cat "$TMP/events")"
grep -q 'chroot sh -c pacman -U --noconfirm /var/tmp/kuhy-rescue-mesa/\*.pkg.tar.zst' "$TMP/events" ||
	fail "repo Mesa installed from the copy: $(cat "$TMP/events")"
[[ -e $M/var/tmp/kuhy-rescue-mesa/mesa-1_26.3.1-3-x86_64.pkg.tar.zst ]] || fail "stick packages copied in"
grep -q 'Done: 0 problem' "$TMP/out" || fail "no problems expected: $(cat "$TMP/out")"

# --- no mesa-git: packages untouched; plain linux entry stays.
setup ""
run repair || fail "repair without mesa-git must exit 0"
grep -q pacman "$TMP/events" && fail "no mesa-git: no pacman"
[[ -e $M/boot/loader/entries/2025-01-11_22-21-46_linux.conf ]] || fail "plain linux entry kept"

# --- removing mesa-git fails: no install on top, problem flagged.
setup +3 mesa-git
CHROOT_FAIL=-Rdd run repair || true
grep -q 'pacman -U' "$TMP/events" && fail "no install after a failed removal"
grep -q 'could not remove mesa-git' "$TMP/out" || fail "failed removal is flagged"

# --- missing kernel modules are flagged.
setup ""
rm "$M/usr/lib/modules/7.3.8-arch1-1/vmlinuz"
run repair || true
grep -q 'no kernel modules for linux 7.3.8.arch1-1' "$TMP/out" || fail "missing modules flagged: $(cat "$TMP/out")"

# --- DRY=1 changes nothing.
setup +2-1 mesa-git
DRY=1 run repair || true
[[ -e $M/boot/loader/entries/2025-01-11_22-21-46_linux+2-1.conf ]] || fail "DRY: entry not renamed"
grep -qx 'default linux-mainline.conf' "$M/boot/loader/loader.conf" || fail "DRY: loader.conf unchanged"
[[ ! -s $TMP/events ]] || fail "DRY: nothing ran: $(cat "$TMP/events")"

# --- rebuild: initramfs and boot loader rebuilt in the chroot.
setup ""
run rebuild || fail "rebuild must exit 0: $(cat "$TMP/out")"
grep -q 'chroot mkinitcpio -P' "$TMP/events" || fail "rebuild runs mkinitcpio"
grep -q 'chroot bootctl update' "$TMP/events" || fail "rebuild updates systemd-boot"

# --- unknown mode: usage, exit 2.
setup ""
set +e
run bogus
rc=$?
set -e
[[ $rc == 2 ]] || fail "unknown mode exits 2, got $rc"

echo "rescue restore: ok"
