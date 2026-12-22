#!/bin/bash

# The disk stage of run_all.sh: on the Arch USB stick, put Arch on a disk.
# run_all.sh loads this file (see part there); it does nothing by itself.
# shellcheck disable=SC2016,SC2034,SC2154

# --- the Arch USB stick: put Arch on a disk ----------------------------------
# Whole disks Arch can go on: not the stick this booted from, not removable,
# not read-only, not USB.
disk_candidates() {
    local stick
    stick="$(lsblk -no PKNAME "$(findmnt -no SOURCE /run/archiso/bootmnt 2>/dev/null)" 2>/dev/null | head -n 1)"
    lsblk -dnpro NAME,TYPE,RM,RO,TRAN | awk -v stick="/dev/$stick" \
        '$2 == "disk" && $3 == 0 && $4 == 0 && $5 != "usb" && $1 != stick && $1 !~ /zram/ { print $1 }'
}

# The disk to erase: named by RUN_ALL_WIPE_DISK, or typed in full by the
# person at the keyboard (the terminal, so it works under curl | bash).
pick_disk() {
    local want="${RUN_ALL_WIPE_DISK:-}" list=()
    mapfile -t list < <(disk_candidates)
    ((${#list[@]})) || { say "  note     no disk here can take Arch" >&2; return 1; }
    if [[ -z "$want" ]]; then
        {
            say "  These disks can take Arch. EVERYTHING on the one you name is erased:"
            lsblk -o NAME,SIZE,MODEL,FSTYPE,LABEL "${list[@]}" | sed 's/^/    /'
        } >&2
        read -rp "  Type the disk to erase (like ${list[0]}), or nothing to stop: " want </dev/tty || return 1
    fi
    [[ -n "$want" && " ${list[*]} " == *" $want "* ]] || { say "  note     '$want' is not one of: ${list[*]}" >&2; return 1; }
    printf '%s' "$want"
}

pick_password() {
    local a="${RUN_ALL_PASSWORD:-}" b
    if [[ -z "$a" ]]; then
        read -rsp "  Password for $NEW_USER: " a </dev/tty || return 1
        read -rsp "  ... and again: " b </dev/tty || return 1
        say "" >&2
        [[ -n "$a" && "$a" == "$b" ]] || { say "  note     the two passwords differ, or are empty" >&2; return 1; }
    fi
    printf '%s' "$a"
}

# part_of <disk> <n>: /dev/sda2, but /dev/nvme0n1p2.
part_of() { if [[ "$1" =~ [0-9]$ ]]; then printf '%sp%s' "$1" "$2"; else printf '%s%s' "$1" "$2"; fi; }

# A name for the PC from what its maker calls it, as another PC named
# archlinux is one too many.
default_hostname() {
    local name
    name="$(cat /sys/class/dmi/id/product_family 2>/dev/null)"
    [[ -n "$name" && "$name" != *[Dd]efault* ]] || name="$(cat /sys/class/dmi/id/product_name 2>/dev/null)"
    name="$(tr '[:upper:]' '[:lower:]' <<<"$name" | tr -cs 'a-z0-9' '-' | sed 's/^-*//; s/-*$//' | cut -c1-30)"
    printf '%s' "${name:-arch-pc}"
}

# copy_wifi <iwd dir> <NetworkManager dir>: the Wi-Fi joined on the stick
# with iwctl comes along, so the first boot is online.
copy_wifi() {
    local f name ssid psk hex
    for f in "$1"/*.psk; do
        [[ -r "$f" ]] || continue
        name="$(basename "$f" .psk)"
        ssid="$name"
        # iwd writes a name with odd characters as = and then hex.
        if [[ "$name" == =* ]]; then
            hex="${name#=}" ssid=""
            while [[ -n "$hex" ]]; do ssid+="\\x${hex:0:2}" hex="${hex:2}"; done
            ssid="$(printf '%b' "$ssid")"
        fi
        psk="$(sed -n 's/^Passphrase=//p' "$f" | head -n 1)"
        [[ -n "$psk" ]] || psk="$(sed -n 's/^PreSharedKey=//p' "$f" | head -n 1)"
        [[ -n "$psk" ]] || continue
        install -d -m 700 "$2"
        (
            umask 077
            printf '[connection]\nid=%s\ntype=wifi\n\n[wifi]\nmode=infrastructure\nssid=%s\n\n[wifi-security]\nkey-mgmt=wpa-psk\npsk=%s\n\n[ipv4]\nmethod=auto\n\n[ipv6]\nmethod=auto\n' \
                "$ssid" "$ssid" "$psk" >"$2/$name.nmconnection"
        )
    done
    return 0
}

disk_partition() {
    umount -R "$TARGET" 2>/dev/null || true
    printf 'label: gpt\nsize=1GiB, type=uefi, name=EFI\ntype=linux, name=root\n' |
        sfdisk --wipe always --wipe-partitions always "$D_DISK"
    udevadm settle
    mkfs.fat -F 32 -n EFI "$D_EFI"
    mkfs.ext4 -q -F -L root "$D_ROOT"
    mount "$D_ROOT" "$TARGET"
    mount --mkdir -o umask=0077 "$D_EFI" "$TARGET/boot"
}

disk_packages() {
    local ucode=()
    if grep -q GenuineIntel /proc/cpuinfo; then ucode=(intel-ucode); fi
    if grep -q AuthenticAMD /proc/cpuinfo; then ucode=(amd-ucode); fi
    # The stick sets up its package keys in the background: wait for them,
    # and take today's keys, as a stick can be months old.
    systemctl start pacman-init.service
    pacman -Sy --needed --noconfirm archlinux-keyring
    # The first boot image is built inside pacstrap and reads this file.
    install -d "$TARGET/etc"
    printf 'KEYMAP=%s\n' "${RUN_ALL_KEYMAP:-pl2}" >"$TARGET/etc/vconsole.conf"
    pacstrap -K "$TARGET" base linux linux-firmware "${ucode[@]}" networkmanager sudo \
        git base-devel openssh github-cli python
}

disk_configure() {
    genfstab -U "$TARGET" >>"$TARGET/etc/fstab"
    ln -sf "/usr/share/zoneinfo/${RUN_ALL_TIMEZONE:-Europe/Warsaw}" "$TARGET/etc/localtime"
    arch-chroot "$TARGET" hwclock --systohc
    sed -i 's/^#en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' "$TARGET/etc/locale.gen"
    arch-chroot "$TARGET" locale-gen
    printf 'LANG=en_US.UTF-8\n' >"$TARGET/etc/locale.conf"
    printf '%s\n' "$D_HOST" >"$TARGET/etc/hostname"
    arch-chroot "$TARGET" systemctl enable NetworkManager systemd-timesyncd fstrim.timer
    copy_wifi /var/lib/iwd "$TARGET/etc/NetworkManager/system-connections"
}

disk_user() {
    arch-chroot "$TARGET" useradd -m -G wheel "$NEW_USER"
    printf '%s:%s\n' "$NEW_USER" "$D_PW" | arch-chroot "$TARGET" chpasswd
    # Arch ships root with an empty password: lock it, sudo is the way in.
    arch-chroot "$TARGET" passwd -l root
    printf '%%wheel ALL=(ALL:ALL) ALL\n' >"$TARGET/etc/sudoers.d/10-wheel"
    chmod 440 "$TARGET/etc/sudoers.d/10-wheel"
}

disk_boot() {
    arch-chroot "$TARGET" bootctl install
    printf 'default arch.conf\ntimeout 3\neditor no\n' >"$TARGET/boot/loader/loader.conf"
    printf 'title   Arch Linux\nlinux   /vmlinuz-linux\ninitrd  /initramfs-linux.img\noptions root=UUID=%s rw\n' \
        "$(blkid -s UUID -o value "$D_ROOT")" >"$TARGET/boot/loader/entries/arch.conf"
}

# The new system gets this script and runs it once, at the first login.
disk_handover() {
    local home="$TARGET/home/$NEW_USER"
    if [[ -f "$HERE/run_all.sh" ]]; then
        cp "$HERE/run_all.sh" "$home/run_all.sh"
    else
        curl -fsSL "$SELF_URL" -o "$home/run_all.sh"
    fi
    : >"$home/.run_all_pending"
    printf '\n# Added by run_all.sh on the Arch USB stick: finish the setup at the first login.\nif [[ -f ~/.run_all_pending && -t 0 ]]; then rm -f ~/.run_all_pending; RUN_ALL_ROLE=%s bash ~/run_all.sh; fi\n' \
        "$ROLE" >>"$home/.bash_profile"
    install -d "$home/.local/state/run_all"
    cp "$STATE/run.log" "$home/.local/state/run_all/disk.log"
    arch-chroot "$TARGET" chown -R "$NEW_USER:$NEW_USER" "/home/$NEW_USER"
    sync
    umount -R "$TARGET"
}

stage_disk() {
    if ! on_stick; then
        say "  ok       not on the Arch USB stick: nothing to install to disk"
        return 0
    fi
    local s rc online=0
    # A dry run asks for no disk and erases none.
    if ((DRY)); then
        N_MISSING=$((N_MISSING + 1))
        say "  missing  Arch on a disk of this PC; it can go on: $(disk_candidates | tr '\n' ' ')"
        return 0
    fi
    ((EUID == 0)) || { failed "disk: run this as root on the stick"; return 0; }
    [[ -d /sys/firmware/efi/efivars ]] || { failed "disk: this PC did not boot the stick in UEFI mode"; return 0; }
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        if curl -fsI --max-time 5 https://archlinux.org >/dev/null 2>&1; then online=1; break; fi
        sleep 3
    done
    ((online)) || { failed "disk: no internet (Wi-Fi: iwctl station wlan0 connect <name>)"; return 0; }
    D_DISK="$(pick_disk)" || { failed "disk: no disk chosen, nothing was erased"; return 0; }
    D_PW="$(pick_password)" || { failed "disk: no password, nothing was erased"; return 0; }
    D_EFI="$(part_of "$D_DISK" 1)"
    D_ROOT="$(part_of "$D_DISK" 2)"
    D_HOST="${RUN_ALL_HOSTNAME:-$(default_hostname)}"
    timedatectl set-ntp true >/dev/null 2>&1
    for s in disk_partition disk_packages disk_configure disk_user disk_boot disk_handover; do
        say "  ...      $D_DISK: ${s#disk_}"
        # Plain command on purpose: inside if or || bash turns set -e off.
        (set -e; "$s") >>"$STATE/run.log" 2>&1
        rc=$?
        ((rc == 0)) || { failed "disk: ${s#disk_} (see $STATE/run.log)"; return 0; }
    done
    N_DONE=$((N_DONE + 1))
    say "  done     Arch is on $D_DISK as '$D_HOST'"
    say "  note     pull the stick out and type: reboot. Log in as $NEW_USER: the setup goes on by itself."
}
