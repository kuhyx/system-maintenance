#!/bin/bash

# What the packages stage of run_all.sh asks of pacman before it installs: no
# lock file left by a power cut, and a full upgrade. setup/run_all_stages.sh
# loads this file; it does nothing by itself.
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
    as_root pacman -Sy --needed --noconfirm archlinux-keyring || return 1
    as_root pacman -Su --noconfirm ${held:+--ignore "$held"} || return 1
    UPGRADE_BROKE=0
}
