#!/bin/bash

# ============================================================================
# Set up a whole Arch PC: the system tuning for its hardware, the packages,
# every repo and what each repo installs. One pasted line:
#
#   curl -fsSL https://raw.githubusercontent.com/kuhyx/system-maintenance/main/run_all.sh | bash
#
# Every step first checks what is there and acts only on what is missing, so
# a second run is cheap and a half-done run can be run again.
#
#   run_all.sh                 all stages, in order
#   run_all.sh tune verify     only the named stages
#   run_all.sh --dry-run       change nothing; say what is missing
#   run_all.sh --list          name the stages
#
# Stages: disk base repos tune packages install verify
#
# On the Arch USB stick (as root, after `iwctl` for Wi-Fi) the same line
# installs Arch first: it asks which disk to erase and for a password, and
# the rest of the setup runs by itself at the first login. Settings, all
# optional: RUN_ALL_WIPE_DISK=/dev/sda (do not ask), RUN_ALL_PASSWORD,
# RUN_ALL_USER, RUN_ALL_HOSTNAME, RUN_ALL_TIMEZONE, RUN_ALL_KEYMAP,
# RUN_ALL_ROLE=main (this PC also runs the one-account services).
# ============================================================================

# The check and do commands are strings that step() evals later.
# shellcheck disable=SC2016
set -uo pipefail

readonly OWNER="${RUN_ALL_OWNER:-kuhyx}"
readonly SRC="${RUN_ALL_SRC:-$HOME/src}"
readonly SELF_REPO="$SRC/system-maintenance"
readonly STATE="${XDG_STATE_HOME:-$HOME/.local/state}/run_all"
readonly SELF_URL="${RUN_ALL_URL:-https://raw.githubusercontent.com/$OWNER/system-maintenance/main/run_all.sh}"
readonly TARGET="${RUN_ALL_TARGET:-/mnt}"
readonly NEW_USER="${RUN_ALL_USER:-kuhy}"
readonly ALL_STAGES=(disk base repos tune packages install verify)
ROLE="${RUN_ALL_ROLE:-extra}"
DRY=0
REBOOT=0
N_OK=0 N_DONE=0 N_MISSING=0 N_FAILED=0
FAILED=()

say() { printf '%s\n' "$*"; }
failed() { N_FAILED=$((N_FAILED + 1)); FAILED+=("$1"); say "  FAILED   $1"; }
as_root() { if ((EUID == 0)); then "$@"; else sudo "$@"; fi; }

# step <label> <check command> <do command>: the one shape every action has.
step() {
    local label="$1" check="$2" act="$3"
    if eval "$check" >/dev/null 2>&1; then
        N_OK=$((N_OK + 1)); say "  ok       $label"; return 0
    fi
    if ((DRY)); then
        N_MISSING=$((N_MISSING + 1)); say "  missing  $label"; return 0
    fi
    say "  ...      $label"
    if eval "$act" >>"$STATE/run.log" 2>&1 && eval "$check" >/dev/null 2>&1; then
        N_DONE=$((N_DONE + 1)); say "  done     $label"
    else
        N_FAILED=$((N_FAILED + 1)); FAILED+=("$label"); say "  FAILED   $label (see $STATE/run.log)"
    fi
}

# need_reboot <label>: a step that can only work after the next boot.
need_reboot() {
    REBOOT=1
    N_MISSING=$((N_MISSING + 1)); say "  reboot   $1"
}

# --- hardware ---------------------------------------------------------------
# Sets HW_RAM_MB HW_THREADS HW_GPU HW_LAPTOP HW_TIER. A tier is what the rest
# of the script reads: small (under 12 GB of RAM), medium (under 24), large.
detect_hardware() {
    HW_RAM_MB=$(($(awk '/^MemTotal:/{print $2}' /proc/meminfo) / 1024))
    HW_THREADS="$(nproc)"
    HW_GPU=none
    local v
    for v in /sys/class/drm/card*/device/vendor; do
        [[ -r "$v" ]] || continue
        case "$(<"$v")" in
            0x10de) HW_GPU=nvidia ;;
            0x1002) [[ "$HW_GPU" == nvidia ]] || HW_GPU=amd ;;
            0x8086) [[ "$HW_GPU" == none ]] && HW_GPU=intel ;;
        esac
    done
    HW_LAPTOP=no
    compgen -G '/sys/class/power_supply/BAT*' >/dev/null && HW_LAPTOP=yes
    if ((HW_RAM_MB < 12000)); then HW_TIER=small
    elif ((HW_RAM_MB < 24000)); then HW_TIER=medium
    else HW_TIER=large; fi
    # kuhy's measured rule (testsAndMisc, DOCS-zswap-vs-zram.md): 35 % of RAM
    # at the 3.2:1 zstd ratio.
    HW_ZRAM_MIB=$((HW_RAM_MB * 112 / 100))
    # One build job per 2 GB of RAM, at most one per thread, at least one.
    HW_JOBS=$((HW_RAM_MB / 2048))
    ((HW_JOBS > HW_THREADS)) && HW_JOBS="$HW_THREADS"
    ((HW_JOBS < 1)) && HW_JOBS=1
    return 0
}

# --- stages -----------------------------------------------------------------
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
    local home="$TARGET/home/$NEW_USER" me="${BASH_SOURCE[0]:-}"
    if [[ -f "$me" ]] && grep -q '^stage_disk()' "$me"; then
        cp "$me" "$home/run_all.sh"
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
    if [[ ! -d /run/archiso ]]; then
        say "  ok       not on the Arch USB stick: nothing to install to disk"
        return 0
    fi
    local s rc online=0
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

stage_base() {
    step "sudo works" 'as_root true' 'false'
    step "git, base-devel, openssh, github-cli, python" \
        'pacman -Q git base-devel openssh github-cli python' \
        'as_root pacman -Sy --needed --noconfirm git base-devel openssh github-cli python'
    step "user services start at boot (linger)" \
        '[[ "$(loginctl show-user "$USER" -p Linger --value)" == yes ]]' \
        'as_root loginctl enable-linger "$USER"'
    step "yay (AUR helper)" 'command -v yay' \
        'rm -rf "$STATE/yay-bin" && git clone -q https://aur.archlinux.org/yay-bin.git "$STATE/yay-bin" && (cd "$STATE/yay-bin" && makepkg -si --noconfirm)'
    if ! gh auth status >/dev/null 2>&1; then
        say "  note     gh is not signed in: private repos are skipped (run: gh auth login)"
    fi
}

# Where a GitHub repo lives on disk: two names differ from ~/src/<name>.
repo_dir() {
    case "$1" in
        todo-app) printf '%s/todo' "$SRC" ;;
        claude-config) printf '%s/.claude' "$HOME" ;;
        *) printf '%s/%s' "$SRC" "$1" ;;
    esac
}

# Every live repo of $OWNER: asked from GitHub when gh is signed in (private
# ones too), else the public ones from the anonymous API.
list_repos() {
    if gh auth status >/dev/null 2>&1; then
        gh repo list "$OWNER" --limit 500 --no-archived --json name -q '.[].name'
    else
        curl -fsSL "https://api.github.com/users/$OWNER/repos?per_page=100" |
            python3 -c 'import json,sys; [print(r["name"]) for r in json.load(sys.stdin) if not r["archived"]]'
    fi
}

stage_repos() {
    mkdir -p "$SRC"
    local name dir names
    names="$(list_repos)" || { say "  FAILED   could not list the repos of $OWNER"; N_FAILED=$((N_FAILED + 1)); FAILED+=("list repos"); return 0; }
    while read -r name; do
        [[ -n "$name" ]] || continue
        dir="$(repo_dir "$name")"
        step "repo $name" "[[ -d '$dir/.git' ]]" "git clone -q 'https://github.com/$OWNER/$name' '$dir'"
    done <<<"$names"
}

# The zram device is swap and its configured size is within 5 % of the wanted
# one. The margin is there because MemTotal moves by a few MB between kernels,
# and a resize has to swap everything back in first.
zram_ok() {
    local have
    have="$(sed -n 's/^zram-size *= *//p' /etc/systemd/zram-generator.conf 2>/dev/null)"
    [[ "$have" =~ ^[0-9]+$ ]] || return 1
    ((have * 100 >= HW_ZRAM_MIB * 95 && have * 100 <= HW_ZRAM_MIB * 105)) || return 1
    grep -q zram < <(swapon --show=NAME --noheadings)
}

stage_tune() {
    say "  note     ${HW_RAM_MB} MB RAM, ${HW_THREADS} threads, GPU ${HW_GPU}, laptop ${HW_LAPTOP}: tier ${HW_TIER}"
    local zram="$SRC/testsAndMisc/linux_configuration/fixes/setup_zram.sh"
    # After a kernel upgrade the running kernel's modules are gone from disk
    # until the next boot, so nothing that loads a module (zram) can work.
    if [[ -d "/lib/modules/$(uname -r)" ]]; then
        step "zram swap of ${HW_ZRAM_MIB} MiB" zram_ok \
            "as_root env ZRAM_SIZE_MIB=$HW_ZRAM_MIB timeout 180 bash '$zram'"
    else
        need_reboot "zram swap (the kernel was upgraded: its modules load after a reboot)"
    fi
    step "build tools use $HW_JOBS jobs" \
        "grep -qs '^MAKEFLAGS=-j$HW_JOBS\$' ~/.config/environment.d/50-run-all.conf" \
        "mkdir -p ~/.config/environment.d && printf 'MAKEFLAGS=-j%s\nCARGO_BUILD_JOBS=%s\nCMAKE_BUILD_PARALLEL_LEVEL=%s\n' $HW_JOBS $HW_JOBS $HW_JOBS > ~/.config/environment.d/50-run-all.conf"
    [[ "$HW_TIER" == small ]] || return 0
    # A small PC gets the kill-before-freeze guard: systemd-oomd ends the
    # biggest user cgroup when memory pressure stays high or swap runs out.
    step "systemd-oomd is on" 'systemctl is-active systemd-oomd' \
        'as_root systemctl enable --now systemd-oomd'
    step "oomd watches the user session" \
        'grep -qs ManagedOOMMemoryPressure=kill /etc/systemd/system/user@.service.d/10-oomd.conf' \
        'as_root install -d /etc/systemd/system/user@.service.d /etc/systemd/system/-.slice.d && printf "[Service]\nManagedOOMMemoryPressure=kill\nManagedOOMMemoryPressureLimit=50%%\n" | as_root tee /etc/systemd/system/user@.service.d/10-oomd.conf && printf "[Slice]\nManagedOOMSwap=kill\n" | as_root tee /etc/systemd/system/-.slice.d/10-oomd.conf && as_root systemctl daemon-reload'
}

stage_packages() {
    # The list holds 32-bit packages (Steam, Wine): they live in multilib.
    step "multilib package repo" 'grep -qx multilib <(pacman-conf --repo-list)' \
        'as_root sed -i "/^#\[multilib\]/,/^#Include/ s/^#//" /etc/pacman.conf && as_root pacman -Sy'
    step "pkgsync timer" 'systemctl --user is-enabled pkgsync.timer' "bash '$SELF_REPO/bin/install_pkgsync.sh'"
    if ((DRY)); then
        python3 "$SELF_REPO/bin/pkgsync.py" diff 2>/dev/null | tail -n 5
    else
        say "  ...      first package sync (long on a new PC)"
        python3 "$SELF_REPO/bin/pkgsync.py" sync </dev/null >>"$STATE/run.log" 2>&1 ||
            say "  note     pkgsync reported problems: ~/.local/state/pkgsync/report.txt"
    fi
}

# auto_deps: fetch what the lock files of the repo in $PWD name, nothing else.
auto_deps() {
    local p
    [[ ! -f uv.lock ]] || uv sync --frozen || return 1
    [[ ! -f pnpm-lock.yaml ]] || pnpm install --frozen-lockfile || return 1
    [[ ! -f package-lock.json ]] || npm ci || return 1
    [[ ! -f bun.lock ]] || bun install --frozen-lockfile || return 1
    for p in pubspec.yaml app/pubspec.yaml; do
        [[ ! -f "$p" ]] || (cd "$(dirname "$p")" && flutter pub get) || return 1
    done
}

# The installer of this repo has passed at the commit checked out now.
stamp_ok() { [[ "$(cat "$STATE/installed/$1" 2>/dev/null)" == "$(git -C "$2" rev-parse HEAD 2>/dev/null)" ]]; }

# install_repo <repo> <needs> <check> <install>: one line of setup/repos.conf.
install_repo() {
    local repo="$1" needs="$2" check="$3" act="$4" need dir
    dir="$(repo_dir "$repo")"
    [[ -d "$dir" ]] || { say "  skip     $repo (not cloned)"; return 0; }
    [[ "$act" != skip ]] || { say "  skip     $repo (nothing to install on a PC)"; return 0; }
    for need in ${needs//,/ }; do
        case "$need" in
            gpu) [[ "$HW_GPU" == nvidia ]] || { say "  skip     $repo (needs an NVIDIA GPU)"; return 0; } ;;
            ram*) ((HW_RAM_MB >= ${need#ram} * 1000)) || { say "  skip     $repo (needs ${need#ram} GB of RAM)"; return 0; } ;;
            main) [[ "$ROLE" == main ]] || { say "  skip     $repo (only on the main PC: RUN_ALL_ROLE=main)"; return 0; } ;;
        esac
    done
    [[ "$act" != auto ]] || act=auto_deps
    [[ "$check" != - ]] || check="stamp_ok '$repo' '$dir'"
    step "install $repo" "cd '$dir' && $check" \
        "cd '$dir' && timeout 3600 $act </dev/null && git rev-parse HEAD >'$STATE/installed/$repo'"
}

# setup/repos.conf holds one line a repo; a cloned repo with no line gets
# its dependencies only.
stage_install() {
    local conf="$SELF_REPO/setup/repos.conf" repo needs check act dir
    local -A seen=()
    mkdir -p "$STATE/installed"
    [[ -r "$conf" ]] || { say "  FAILED   no $conf"; N_FAILED=$((N_FAILED + 1)); FAILED+=("repos.conf"); return 0; }
    while IFS='|' read -r repo needs check act; do
        repo="${repo// /}"; needs="${needs// /}"
        [[ -n "$repo" && "$repo" != \#* ]] || continue
        check="${check#"${check%%[![:space:]]*}"}"; check="${check%"${check##*[![:space:]]}"}"
        act="${act#"${act%%[![:space:]]*}"}"; act="${act%"${act##*[![:space:]]}"}"
        seen[$repo]=1
        install_repo "$repo" "$needs" "$check" "$act"
    done <"$conf"
    for dir in "$SRC"/*/; do
        repo="$(basename "$dir")"
        [[ -d "$dir/.git" && -z "${seen[$repo]:-}" ]] || continue
        install_repo "$repo" - - auto
    done
}

stage_verify() {
    step "no failed system unit" '[[ -z "$(systemctl --failed --no-legend --plain)" ]]' 'false'
    step "no failed user unit" '[[ -z "$(systemctl --user --failed --no-legend --plain)" ]]' 'false'
    step "1 GB of memory is free to use" '(( $(awk "/^MemAvailable:/{print \$2}" /proc/meminfo) > 1000000 ))' 'false'
    step "10 GB of disk is free" '(( $(df --output=avail -k / | tail -1) > 10000000 ))' 'false'
}

main() {
    local stages=() arg
    for arg in "$@"; do
        case "$arg" in
            --dry-run) DRY=1 ;;
            --list) say "${ALL_STAGES[*]}"; return 0 ;;
            -h | --help) say "run_all.sh [--dry-run] [--list] [stage ...]   stages: ${ALL_STAGES[*]}"; return 0 ;;
            -*) say "unknown option: $arg"; return 2 ;;
            *) stages+=("$arg") ;;
        esac
    done
    if ((${#stages[@]} == 0)); then
        # On the USB stick only the disk gets done: the rest needs the new
        # system running, and starts there at the first login.
        if [[ -d /run/archiso ]]; then stages=(disk); else stages=("${ALL_STAGES[@]}"); fi
    fi
    mkdir -p "$STATE"
    detect_hardware
    # sudo forgets the password after some minutes and a full run takes
    # hours: ask once, then keep it fresh until the script ends.
    if ((EUID != 0 && DRY == 0)) && ! sudo -n true 2>/dev/null; then
        sudo -v || { say "sudo is needed: run this in a terminal, as a user who may use sudo"; return 1; }
        (while sleep 50; do sudo -n -v 2>/dev/null || exit 0; done) &
        # shellcheck disable=SC2064
        trap "kill $! 2>/dev/null" EXIT
    fi
    for arg in "${stages[@]}"; do
        declare -F "stage_$arg" >/dev/null || { say "no such stage: $arg"; return 2; }
        say "== $arg"
        "stage_$arg"
    done
    say "== summary: $N_OK already there, $N_DONE set up, $N_MISSING missing, $N_FAILED failed"
    ((REBOOT == 0)) || say "   reboot this PC, then run this again: some steps wait for the new kernel"
    ((N_FAILED == 0)) || { printf '   failed: %s\n' "${FAILED[@]}"; return 1; }
}

# Sourced (by the tests): define everything, run nothing.
if ! (return 0 2>/dev/null); then main "$@"; fi
