#!/bin/bash
# Rescue for kuhy's desktop: run FROM THE SYSTEMRESCUE USB, never from the installed system.
# First written by Claude 2026-12-05 (NVK test boot); updated 2026-12-07 for
# linux-mainline + mesa-git. Read README.txt next to this file.
#
#   bash restore.sh           check the disk, make the normal kernel (linux) the default
#                             (linux-mainline stays in the menu), put back the repo Mesa
#                             if mesa-git is installed, report what looks wrong
#   bash restore.sh boot      also copy back the known-good /boot saved on 2026-12-05
#                             (old kernel: only if "rebuild" did not help)
#   bash restore.sh rebuild   also rebuild every initramfs and reinstall systemd-boot from the
#                             installed system (use this after kernel updates)
#   DRY=1 bash restore.sh ... print what would run, change nothing
#
# The source lives in ~/src/system-maintenance/rescue/ (tests/test_rescue_restore.sh).
# Test hooks: RS_ROOT_PART, RS_ESP_PART, RS_EFIVARS, RS_USB, RS_CHROOT.
set -u

ROOT_PART=${RS_ROOT_PART:-/dev/disk/by-partuuid/376f1e71-821b-4a40-b749-791eee0e18a7} # nvme0n1p2, ext4, /
ESP_PART=${RS_ESP_PART:-/dev/disk/by-partuuid/f510d665-d474-4afd-b607-1016fe4fbb5e}   # nvme0n1p1, vfat, /boot
EFIVARS=${RS_EFIVARS:-/sys/firmware/efi/efivars}
USB=${RS_USB:-/run/archiso/bootmnt}/kuhy-rescue
CHROOT=${RS_CHROOT:-arch-chroot}
MNT=${MNT:-/mnt/kuhy-root}
BACKUP=/var/backups/known-good-2026-12-05
LOADER_GUID=4a67b082-0a4c-41cf-b6c7-440b29bb8c4f
# Entry id; on disk it may carry boot tries (..._linux+3.conf, ..._linux+0-3.conf).
LINUX_ENTRY=2025-01-11_22-21-46_linux
MODE=${1:-repair}
DRY=${DRY:-0}

run() { echo "+ $*"; [[ $DRY == 1 ]] || "$@"; }
step() { printf '\n=== %s\n' "$*"; }
warn() { echo "!!! $*"; PROBLEMS=$((PROBLEMS + 1)); }
PROBLEMS=0

case $MODE in repair | boot | rebuild) ;; *) sed -n '2,16p' "$0"; exit 2 ;; esac

if [[ "$(findmnt -no SOURCE / 2>/dev/null)" == "$(readlink -f "$ROOT_PART")" && $DRY != 1 ]]; then
    echo "This is the installed system itself. Boot the SystemRescue USB and run this from there."
    exit 1
fi
for p in "$ROOT_PART" "$ESP_PART"; do
    [[ -e $p ]] || { echo "Cannot find $p. Is this the right PC? lsblk shows:"; lsblk; exit 1; }
done

step "1/7 Check and repair the root filesystem (ext4)"
if [[ $DRY == 1 ]] || ! findmnt -S "$ROOT_PART" >/dev/null; then
    run e2fsck -f -y "$ROOT_PART"
    rc=$?
    ((rc >= 4)) && warn "e2fsck exit $rc: errors left uncorrected; run 'e2fsck -f $ROOT_PART' by hand"
else
    echo "root is already mounted somewhere; skipping fsck"
fi
step "   ...and the EFI partition (vfat)"
findmnt -S "$ESP_PART" >/dev/null || run fsck.vfat -a "$ESP_PART"

step "2/7 Mount root at $MNT and the EFI partition at $MNT/boot"
run mkdir -p "$MNT"
findmnt -M "$MNT" >/dev/null || run mount "$ROOT_PART" "$MNT" || { echo "mount failed"; exit 1; }
findmnt -M "$MNT/boot" >/dev/null || run mount "$ESP_PART" "$MNT/boot" || { echo "ESP mount failed"; exit 1; }

ENTRIES=$MNT/boot/loader/entries
step "3/7 Clear the one-time boot and make the normal kernel (linux) the default"
for var in LoaderEntryOneShot LoaderEntryDefault; do
    f=$EFIVARS/$var-$LOADER_GUID
    if [[ -e $f ]]; then
        run chattr -i "$f"
        run rm -f "$f"
    fi
done
[[ -d $EFIVARS ]] || warn "not booted in UEFI mode: cannot clear EFI variables (boot the USB in UEFI mode)"
# Boot tries off for linux: a used-up entry (+0-3) would be sorted last.
for f in "$ENTRIES/$LINUX_ENTRY"+*.conf; do
    [[ -e $f ]] && run mv "$f" "$ENTRIES/$LINUX_ENTRY.conf"
done
echo "+ loader.conf: default $LINUX_ENTRY.conf (linux-mainline stays in the menu)"
if [[ $DRY != 1 ]]; then
    conf=$MNT/boot/loader/loader.conf
    { grep -v '^default' "$conf" 2>/dev/null; printf 'default %s.conf\n' "$LINUX_ENTRY"; } >"$conf.new" &&
        mv "$conf.new" "$conf"
fi

step "4/7 Remove the NVK test of 2026-12-05 (if any is left)"
run rm -f "$ENTRIES/nvk-test.conf" \
    "$MNT/etc/systemd/system/multi-user.target.wants/nvk-test-setup.service" \
    "$MNT/etc/systemd/system/multi-user.target.wants/nvk-test-guard.service" \
    "$MNT/etc/systemd/system/nvk-test-setup.service" "$MNT/etc/systemd/system/nvk-test-guard.service" \
    "$MNT/usr/local/sbin/nvk-test"
run rm -rf "$MNT/usr/local/share/nvk-test"

step "5/7 Put back the repo Mesa if mesa-git is installed"
installed() { compgen -G "$MNT/var/lib/pacman/local/$1-[0-9]*" >/dev/null; }
gits=()
for p in mesa-git lib32-mesa-git; do installed "$p" && gits+=("$p"); done
if ((${#gits[@]} == 0)); then
    echo "no mesa-git installed; Mesa left as it is"
else
    # The copy on the stick is repo Mesa 26.3.1 that drew X on 2026-12-07
    # (":" in the file names became "_": FAT has no ":"; pacman reads the
    # package, not its name). x-guard's own copy may hold mesa-git by now.
    pkgs=("$USB"/good-mesa/*.pkg.tar.zst)
    if [[ ! -e ${pkgs[0]} ]]; then
        warn "no repo Mesa packages on the stick ($USB/good-mesa); Mesa left as it is"
    else
        tmp=/var/tmp/kuhy-rescue-mesa
        run mkdir -p "$MNT$tmp"
        run cp "${pkgs[@]}" "$MNT$tmp/"
        # Remove first: pacman --noconfirm answers "no" to "remove mesa-git?".
        if run "$CHROOT" "$MNT" pacman -Rdd --noconfirm "${gits[@]}"; then
            run "$CHROOT" "$MNT" sh -c "pacman -U --noconfirm $tmp/*.pkg.tar.zst" ||
                warn "repo Mesa did not install: X will not start. In a shell: arch-chroot $MNT pacman -U $tmp/*.pkg.tar.zst"
        else
            warn "could not remove ${gits[*]}; Mesa left as it is"
        fi
    fi
fi

step "6/7 Boot files ($MODE)"
if [[ $MODE == boot ]]; then
    SRC=$MNT$BACKUP/boot
    [[ -d $SRC ]] || SRC=$USB/known-good/boot   # copy on the rescue USB
    if [[ -d $SRC ]]; then
        echo "known-good /boot from $SRC"
        run cp -R "$SRC/." "$MNT/boot/"
        run rm -f "$ENTRIES/nvk-test.conf"
    else
        warn "no known-good /boot on the disk or the USB; try: bash restore.sh rebuild"
    fi
elif [[ $MODE == rebuild ]]; then
    run "$CHROOT" "$MNT" dkms autoinstall
    run "$CHROOT" "$MNT" mkinitcpio -P
    run "$CHROOT" "$MNT" bootctl install --esp-path=/boot --no-variables
    run "$CHROOT" "$MNT" bootctl update --esp-path=/boot --no-variables
fi

step "7/7 Sanity check"
for f in vmlinuz-linux initramfs-linux.img initramfs-linux-fallback.img EFI/BOOT/BOOTX64.EFI \
    "loader/entries/$LINUX_ENTRY.conf"; do
    [[ -s $MNT/boot/$f ]] || warn "missing /boot/$f (fix: bash restore.sh rebuild)"
done
# The kernel modules of the installed linux package (7.3.8.arch1-1 -> 7.3.8-arch1-1).
pkg=$(compgen -G "$MNT/var/lib/pacman/local/linux-[0-9]*" | head -1)
ver=${pkg##*/linux-}
kver=${ver/.arch/-arch}
if [[ -z $pkg ]]; then
    warn "the linux package is not installed (fix: arch-chroot $MNT pacman -S linux)"
elif [[ ! -s $MNT/usr/lib/modules/$kver/vmlinuz ]]; then
    warn "no kernel modules for linux $ver (fix: arch-chroot $MNT pacman -S linux, then restore.sh rebuild)"
else
    echo "linux $ver: kernel modules present"
fi
echo "boot entries now:"; ls "$ENTRIES/"
echo "loader.conf:"; cat "$MNT/boot/loader/loader.conf"

[[ $DRY == 1 ]] || {
    sync
    echo "Restored with restore.sh $MODE from SystemRescue on $(date)" >>"$MNT/var/log/kuhy-rescue.txt"
}
step "Done: $PROBLEMS problem(s) flagged above"
echo "linux boots by default now. To go back to linux-mainline later: delete the"
echo "'default' line in /boot/loader/loader.conf (or ask Claude)."
echo "Next: umount -R $MNT && reboot   (remove the USB stick while it restarts)"
