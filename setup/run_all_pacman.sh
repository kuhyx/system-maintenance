#!/bin/bash

# What the packages stage of run_all.sh asks of pacman before it installs: no
# lock file left by a power cut, a wait for the lock of a pacman that runs,
# downloads in a process of their own, and a full upgrade.
# setup/run_all_stages.sh loads this file; it does nothing by itself.
# shellcheck disable=SC2034,SC2154

PACMAN_LOCK="${RUN_ALL_PACMAN_LOCK:-/var/lib/pacman/db.lck}"
PACMAN_LOG="${RUN_ALL_PACMAN_LOG:-/var/log/pacman.log}"

# lock_stale: pacman's lock file is older than this boot, so no running
# process owns it: the PC went down in the middle of a transaction. Until it
# is gone each transaction fails ("unable to lock database"). On the Yoga one
# from 5 November failed the hold of godot and each of 320 installs.
lock_stale() {
    local boot made
    boot="$(awk '/^btime /{print $2}' /proc/stat)"
    made="$(stat -c %Y "$PACMAN_LOCK" 2>/dev/null)" || return 1
    [[ "$boot" =~ ^[0-9]+$ ]] && ((made < boot))
}

# The seconds one run waits for the lock of another pacman, and how many of
# them are left. 1200: the upgrade of 581 packages on the Yoga held the lock
# for 6 minutes.
LOCK_WAIT="${RUN_ALL_LOCK_WAIT:-1200}"
LOCK_LEFT="$LOCK_WAIT"

# lock_wait: wait until no pacman holds the lock. A lock file made in this
# boot belongs to a pacman that runs now, and a second pacman does not wait
# for it: it fails at once. 1 when the lock is still held and the run has no
# seconds left to wait.
lock_wait() {
    [[ -e "$PACMAN_LOCK" ]] || return 0
    echo "another pacman holds $PACMAN_LOCK: this run waits for it, $LOCK_LEFT s more at most"
    while [[ -e "$PACMAN_LOCK" ]]; do
        ((LOCK_LEFT > 0)) || { echo "the lock is still held: this run waits no more"; return 1; }
        sleep 5
        LOCK_LEFT=$((LOCK_LEFT - 5))
    done
}

# pac <arguments>: pacman as root, once the lock is free, and again when
# another pacman took the lock first all the same. On the Yoga, 2026-12-23
# 08:18: the hold of godot was the first pacman call as root after the boot,
# the pacman wrapper of the PC started the PC's own upgrade inside that call,
# the upgrade held the lock for 2 s, and the wrapper refused the install
# ("Another pacman/pamac transaction is holding the database lock"). The lock
# was gone again when the call came back, so the text of the refusal counts
# as well as the lock file.
pac() {
    local seen rc
    seen="$(mktemp)" || return 1
    while :; do
        rc=0
        lock_wait || { rc=1; break; }
        as_root pacman "$@" 2>&1 | tee "$seen" || rc=$?
        ((rc)) || break
        [[ -e "$PACMAN_LOCK" ]] || grep -qi 'lock database\|database lock' "$seen" || break
        ((LOCK_LEFT > 0)) || break
        echo "another pacman took the lock first: this run asks again"
        sleep 5
        LOCK_LEFT=$((LOCK_LEFT - 5))
    done
    rm -f -- "$seen"
    return "$rc"
}

# lock_note: when the wait ran out, say why the steps above failed.
lock_note() {
    ((LOCK_LEFT > 0)) ||
        say "  note     another pacman kept its lock ($PACMAN_LOCK) for the $LOCK_WAIT s this run waits: run this again when that one is done"
}

SYSUSERS_D="${RUN_ALL_SYSUSERS_D:-/etc/sysusers.d}"

# download_user_ok: pacman.conf names a user for the downloads (DownloadUser)
# and the PC has that user, so a process of its own downloads: the pacman.conf
# of Arch has that line. With no such line pacman itself downloads, and a
# pacman-git build (AUR) then never starts the first hook of that
# transaction: the child that should become the hook frees pacman's curl
# handle (libalpm, _alpm_run_chroot) and waits there for ever, with the lock
# held. On the Yoga, 2026-12-23, curl 8.24.0: two installs stood still that
# way. Measured there in a scratch root, two small packages and one hook:
# pacman-git 7.1.0.r18 with no such line still ran after 40 s, with the line
# it was done in 2 s; the pacman of Arch (7.1.0.r9) was done in 2 s both
# ways. The source of the two is the same at that place, so why they differ
# is not known; pacman-git makes no user alpm either.
download_user_ok() {
    local user
    user="$(sed -n 's/^DownloadUser[[:space:]]*=[[:space:]]*//p' "$PACMAN_CONF" 2>/dev/null | tail -n 1)"
    user="${user%%[[:space:]]*}"
    [[ -n "$user" ]] && id -u "$user" >/dev/null 2>&1
}

# download_user_set: the user alpm, made the way the pacman package makes it,
# and the line that names it, under [options]. No package of Arch makes
# /etc/sysusers.d, so the folder is made first.
download_user_set() {
    if ! id -u alpm >/dev/null 2>&1; then
        as_root mkdir -p "$SYSUSERS_D" || return 1
        printf '%s\n' 'u! alpm - "Arch Linux Package Management" -' |
            as_root tee "$SYSUSERS_D/alpm.conf" >/dev/null || return 1
        as_root systemd-sysusers "$SYSUSERS_D/alpm.conf" || return 1
    fi
    if grep -q '^DownloadUser' "$PACMAN_CONF"; then
        as_root sed -i 's/^DownloadUser.*/DownloadUser = alpm/' "$PACMAN_CONF"
    else
        as_root sed -i '0,/^\[options\]/ s/^\[options\]/&\nDownloadUser = alpm/' "$PACMAN_CONF"
    fi
}

# held_names: the packages setup/pins.conf holds, with commas between them.
held_names() {
    setup_file pins.conf 2>/dev/null | awk '$1 !~ /^#/ && NF > 1 {printf "%s%s", sep, $1; sep = ","}'
}

# upgraded_ok: a full upgrade started in the last day (pacman.log dates each
# one) and no package waits for one. `pacman -Qu` prints four words for a
# package that waits and a fifth, [ignored], for one pacman.conf holds. A
# package of pins.conf does not count either: its hold is set after this step.
upgraded_ok() {
    local last
    last="$(grep -a 'starting full system upgrade' "$PACMAN_LOG" 2>/dev/null | tail -n 1)"
    [[ "$last" == \[*\]* ]] || return 1 # no line: `date -d ""` would say today
    last="${last#\[}"
    last="$(date -d "${last%%\]*}" +%s 2>/dev/null)" || return 1
    (($(date +%s) - last < 86400)) || return 1
    ! awk -v held="$(held_names)" '
        BEGIN { n = split(held, h, ","); for (i = 1; i <= n; i++) skip[h[i]] = 1 }
        NF == 4 && !($1 in skip) { waits = 1 }
        END { exit !waits }' < <(pacman -Qu 2>/dev/null)
}

# upgrade_all: the keyring first (after weeks off, new packages are signed
# with keys the old one lacks), then every package but the held ones.
# UPGRADE_BROKE stays 1 when it fails: the package lists are then new and the
# packages old, and an install on top of that can break both.
upgrade_all() {
    local held
    held="$(held_names)"
    UPGRADE_BROKE=1
    pac -Sy --needed --noconfirm archlinux-keyring || return 1
    pac -Su --noconfirm ${held:+--ignore "$held"} || return 1
    UPGRADE_BROKE=0
}

# yay_serial_ok: yay clones one AUR repo at a time. Its default is many at
# once, and the AUR server resets those: on the EliteBook, 2026-12-23, 56 of
# 143 clones ended in "Connection reset by peer", so yay installed none of
# them. yay has no option for it, only this key of its config file.
YAY_CONF="${XDG_CONFIG_HOME:-$HOME/.config}/yay/config.json"
yay_serial_ok() {
    python3 -c 'import json, sys
sys.exit(json.load(open(sys.argv[1])).get("maxconcurrentdownloads") != 1)' "$YAY_CONF" 2>/dev/null
}

# yay_serial_set: write the key and keep the others. A file that is not JSON
# stays as it is, and the step fails.
yay_serial_set() {
    mkdir -p "$(dirname "$YAY_CONF")"
    python3 -c 'import json, os, sys
path = sys.argv[1]
conf = json.load(open(path)) if os.path.exists(path) and os.path.getsize(path) else {}
conf["maxconcurrentdownloads"] = 1
with open(path + ".new", "w") as f:
    json.dump(conf, f, indent="\t")
    f.write("\n")
os.replace(path + ".new", path)' "$YAY_CONF"
}

MAKEPKG_CONF="${RUN_ALL_MAKEPKG_CONF:-/etc/makepkg.conf}"

# makepkg_zstd_words: the zstd command that makepkg packs a built package
# with, one word a line. The files are read in makepkg's own order: the main
# file, its .d folder, then the owner's file (for /etc/makepkg.conf only).
makepkg_zstd_words() (
    set +eu # a line of such a file may read a variable that is not set
    shopt -s nullglob
    own="${XDG_CONFIG_HOME:-$HOME/.config}/pacman/makepkg.conf"
    [[ -r "$own" ]] || own="$HOME/.makepkg.conf"
    [[ "$MAKEPKG_CONF" == /etc/makepkg.conf ]] || own=
    for f in "$MAKEPKG_CONF" "$MAKEPKG_CONF.d"/*.conf $own; do
        # shellcheck disable=SC1090
        [[ ! -r "$f" ]] || source "$f"
    done 2>/dev/null
    ((${#COMPRESSZST[@]} == 0)) || printf '%s\n' "${COMPRESSZST[@]}"
)

# makepkg_zstd_ok: no --ultra and no level of 10 or more. The makepkg.conf of
# an install from before 2023 has `--ultra -20`: on the EliteBook, 2026-12-23,
# the build of activitywatch-bin took 147 s and zstd ran for over 105 s of it,
# for a file that pacman reads once. A PC with no such line is fine as it is.
makepkg_zstd_ok() {
    local word
    while read -r word; do
        [[ "$word" != --ultra && ! "$word" =~ ^-[1-9][0-9]$ ]] || return 1
    done < <(makepkg_zstd_words)
}

# makepkg_zstd_set: the line of a new install, in a file of the .d folder
# (makepkg reads it since pacman 6.1), so makepkg.conf stays the package's.
makepkg_zstd_set() {
    as_root install -d "$MAKEPKG_CONF.d" || return 1
    printf '%s\n' '# From run_all.sh of system-maintenance: zstd at its own level, as in the' \
        '# makepkg.conf of a new install. The level 20 of the old file took minutes.' \
        'COMPRESSZST=(zstd -c -T0 -)' |
        as_root tee "$MAKEPKG_CONF.d/90-zstd-level.conf" >/dev/null
}

# autorandr_retry: autorandr 1.15 dies when a process ends while it reads
# /proc/<pid>/environ, which happens at the start of a PC, when many do. Its
# unit then stays failed: on the EliteBook, 2026-12-23 17:31, one of the three
# runs of that start. A second run is fine, so systemd makes one; with a fault
# that stays, the ninth start in a minute is refused and the unit is failed.
AUTORANDR_CONF="${RUN_ALL_AUTORANDR_CONF:-/etc/systemd/system/autorandr.service.d/10-retry.conf}"
autorandr_retry() {
    step "autorandr runs again after a crash" \
        "! pacman -Qq autorandr || grep -qsx Restart=on-failure '$AUTORANDR_CONF'" autorandr_retry_set
}
autorandr_retry_set() {
    as_root install -d "${AUTORANDR_CONF%/*}" || return 1
    printf '%s\n' '# From run_all.sh of system-maintenance: autorandr 1.15 can crash at boot.' \
        '[Unit]' StartLimitIntervalSec=60 StartLimitBurst=8 '[Service]' Restart=on-failure RestartSec=5 |
        as_root tee "$AUTORANDR_CONF" >/dev/null && as_root systemctl daemon-reload
}
