#!/bin/bash

# The stages of run_all.sh that need the repos on disk: tune, packages,
# install, verify. run_all.sh loads this file (see part there); it does
# nothing by itself.
# shellcheck disable=SC2016,SC2034,SC2154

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

PROFILE_D="${RUN_ALL_PROFILE_D:-/etc/profile.d}"

# ~/.local/bin on the PATH of each new terminal (a login shell reads
# /etc/profile.d) and of each user unit (the user manager reads
# environment.d). run_all.sh adds it to its own PATH only, so what the
# installers put there (claude, the uv tools) was "not found" after the run.
local_bin_ok() {
    grep -qs local/bin "$PROFILE_D/10-local-bin.sh" &&
        grep -qs local/bin ~/.config/environment.d/49-local-bin.conf
}

local_bin_set() {
    printf '%s\n' 'case ":$PATH:" in *":$HOME/.local/bin:"*) ;; *) PATH="$HOME/.local/bin:$PATH" ;; esac' |
        as_root tee "$PROFILE_D/10-local-bin.sh" >/dev/null || return 1
    mkdir -p ~/.config/environment.d
    printf '%s\n' 'PATH=${HOME}/.local/bin:${PATH}' >~/.config/environment.d/49-local-bin.conf
}

stage_tune() {
    say "  note    ${HW_RAM_MB} MB RAM, ${HW_THREADS} threads, GPU ${HW_GPU}, laptop ${HW_LAPTOP}: tier ${HW_TIER}"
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
    step "$HOME/.local/bin on the PATH" local_bin_ok local_bin_set
    [[ "$HW_TIER" == small ]] || return 0
    # A small PC gets the kill-before-freeze guard: systemd-oomd ends the
    # biggest user cgroup when memory pressure stays high or swap runs out.
    step "systemd-oomd is on" 'systemctl is-active systemd-oomd' \
        'as_root systemctl enable --now systemd-oomd'
    step "oomd watches the user session" \
        'grep -qs ManagedOOMMemoryPressure=kill /etc/systemd/system/user@.service.d/10-oomd.conf' \
        'as_root install -d /etc/systemd/system/user@.service.d /etc/systemd/system/-.slice.d && printf "[Service]\nManagedOOMMemoryPressure=kill\nManagedOOMMemoryPressureLimit=50%%\n" | as_root tee /etc/systemd/system/user@.service.d/10-oomd.conf && printf "[Slice]\nManagedOOMSwap=kill\n" | as_root tee /etc/systemd/system/-.slice.d/10-oomd.conf && as_root systemctl daemon-reload'
}

PACMAN_CONF="${RUN_ALL_PACMAN_CONF:-/etc/pacman.conf}"

# pin_held <package>: pacman.conf names it in IgnorePkg, so an upgrade of the
# system leaves it alone.
pin_held() {
    local words word
    read -ra words < <(sed -n 's/^IgnorePkg[[:space:]]*=//p' "$PACMAN_CONF" 2>/dev/null | tr '\n' ' ')
    for word in "${words[@]}"; do
        [[ "$word" != "$1" ]] || return 0
    done
    return 1
}

pin_hold() {
    if grep -q '^IgnorePkg' "$PACMAN_CONF"; then
        as_root sed -i "0,/^IgnorePkg/ s/^IgnorePkg.*/& $1/" "$PACMAN_CONF"
    else
        as_root sed -i "0,/^\[options\]/ s/^\[options\]/&\nIgnorePkg = $1/" "$PACMAN_CONF"
    fi
}

pin_ok() { [[ "$(pacman -Q "$1" 2>/dev/null)" == "$1 $2" ]] && pin_held "$1"; }

# pin_set <package> <version>: put this version in (the Arch archive keeps
# every old package) and hold it.
pin_set() {
    local url="https://archive.archlinux.org/packages/${1:0:1}/$1/$1-$2"
    [[ "$(pacman -Q "$1" 2>/dev/null)" == "$1 $2" ]] ||
        pac -U --noconfirm "$url-x86_64.pkg.tar.zst" ||
        pac -U --noconfirm "$url-any.pkg.tar.zst" || return 1
    pin_held "$1" || pin_hold "$1"
}

stage_packages() {
    local name version
    declare -F lock_stale >/dev/null || part run_all_pacman
    step "no pacman lock left from before this boot" '! lock_stale' 'as_root rm -f -- "$PACMAN_LOCK"'
    # Before the first download: without it a hook can wait for ever.
    step "pacman downloads as a user of its own" download_user_ok download_user_set
    # The list holds 32-bit packages (Steam, Wine): they live in multilib.
    # pac, here and below: a pacman that runs now (the PC's own update after
    # a boot) holds the lock, so each call waits for it and asks again.
    step "multilib package repo" 'grep -qx multilib <(pacman-conf --repo-list)' \
        'as_root sed -i "/^#\[multilib\]/,/^#Include/ s/^#//" /etc/pacman.conf && pac -Sy'
    # Before any install: after weeks off, the package lists on the PC name
    # files the mirrors no longer have (207 of 455 on the Yoga), and new
    # lists without an upgrade leave a new package on old libraries.
    UPGRADE_BROKE=0
    step "packages upgraded in the last day" upgraded_ok upgrade_all
    ((REBOOT)) || [[ -d "/lib/modules/$(uname -r)" ]] ||
        need_reboot "the new kernel (the upgrade replaced the running one)"
    if ((UPGRADE_BROKE)); then
        say "  skip     the held packages and the package sync (they wait for the upgrade)"
        lock_note
        return 0
    fi
    # Before the package sync: it installs only what is not there, so a held
    # package stays at its version.
    while read -r name version _ <&3; do
        [[ -n "$name" && "$name" != \#* ]] || continue
        step "$name held at $version" "pin_ok '$name' '$version'" "pin_set '$name' '$version'"
    done 3< <(setup_file pins.conf 2>/dev/null)
    step "yay fetches one AUR repo at a time" yay_serial_ok yay_serial_set
    step "makepkg packs at zstd's own level" makepkg_zstd_ok makepkg_zstd_set
    if ((DRY)) && [[ ! -r "$SELF_REPO/bin/pkgsync.py" ]]; then
        N_MISSING=$((N_MISSING + 1)); say "  missing  first package sync (its package lists come with the repos)"
    elif ((DRY)); then
        python3 "$SELF_REPO/bin/pkgsync.py" diff 2>/dev/null | tail -n 5
    else
        say "  ...      first package sync (long on a new PC)"
        printf '\n##### %s package sync\n' "$(date +%T)" >>"$STATE/run.log"
        # pkgsync starts nothing while the lock file is there.
        lock_wait >>"$STATE/run.log" 2>&1 || true
        python3 "$SELF_REPO/bin/pkgsync.py" sync </dev/null >>"$STATE/run.log" 2>&1 ||
            say "  note     pkgsync reported problems: ~/.local/state/pkgsync/report.txt"
    fi
    lock_note
    # After the sync: a timer that is turned on late starts a sync at once.
    step "pkgsync timer" 'systemctl --user is-enabled pkgsync.timer' "bash '$SELF_REPO/bin/install_pkgsync.sh'"
    autorandr_retry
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
# The install command runs in its own bash (so one time limit covers all of
# it): that bash must know this function.
export -f auto_deps

# The installer of this repo has passed at the commit checked out now.
stamp_ok() { [[ "$(cat "$STATE/installed/$1" 2>/dev/null)" == "$(git -C "$2" rev-parse HEAD 2>/dev/null)" ]]; }

# How the owner makes a file that an installer waits for.
file_hint() {
    case "$1" in
        .config/crdt-sync/*) printf 'copy ~/.config/crdt-sync from the main PC' ;;
        */firebase_auth.json) printf 'cd %s/utils/crdt-sync && python3 -m tool.seed_session --help' "$SRC" ;;
        */signal-bot/.env) printf 'cd %s/signal-bot && bash scripts/register_bot.sh' "$SRC" ;;
        *) printf 'make it, or copy it from the main PC' ;;
    esac
}

# install_repo <repo> <needs> <check> <install>: one line of setup/repos.conf.
install_repo() {
    local repo="$1" needs="$2" check="$3" act="$4" need dir io='</dev/null' fg=''
    dir="$(repo_dir "$repo")"
    # A repo that a dry run would clone goes on, to the line below the needs.
    [[ -d "$dir" || -n "${TO_CLONE[$dir]:-}" ]] || { say "  skip     $repo (not cloned)"; return 0; }
    [[ "$act" != skip ]] || { say "  skip     $repo (nothing to install on a PC)"; return 0; }
    [[ "$act" != auto ]] || act=auto_deps
    [[ "$check" != - ]] || check="stamp_ok '$repo' '$dir'"
    for need in ${needs//,/ }; do
        case "$need" in
            gpu) [[ "$HW_GPU" == nvidia ]] || { say "  skip     $repo (needs an NVIDIA GPU)"; return 0; } ;;
            ram*) ((HW_RAM_MB >= ${need#ram} * 1000)) || { say "  skip     $repo (needs ${need#ram} GB of RAM)"; return 0; } ;;
            main) [[ "$ROLE" == main ]] || { say "  skip     $repo (only on the main PC: RUN_ALL_ROLE=main)"; return 0; } ;;
        esac
    done
    [[ -d "$dir" ]] || { N_MISSING=$((N_MISSING + 1)); say "  missing  install $repo (once it is cloned)"; return 0; }
    # What only the owner can give. Asked for only while the repo is not
    # installed: an installed one needs no terminal and no session.
    if ! (cd "$dir" && eval "$check") >/dev/null 2>&1; then
        for need in ${needs//,/ }; do
            case "$need" in
                tty | ask:*)
                    # With its answers there it asks nothing.
                    [[ "$need" == tty || ! -e "$HOME/${need#ask:}" ]] || continue
                    has_tty || { turn "$repo asks questions" "run this script in a terminal"; return 0; }
                    # The installer gets the terminal; the screen and the
                    # log both get what it prints.
                    io='</dev/tty 2>&1 | tee /dev/tty' fg=--foreground ;;
                file:*)
                    [[ -r "$HOME/${need#file:}" ]] ||
                        { turn "$repo waits for ~/${need#file:}" "$(file_hint "${need#file:}")"; return 0; } ;;
                gh)
                    gh auth status >/dev/null 2>&1 ||
                        { turn "$repo waits for the GitHub sign-in" "gh auth login"; return 0; } ;;
            esac
        done
    fi
    step "install $repo" "cd '$dir' && $check" \
        "cd '$dir' && timeout $fg 3600 bash -c $(printf '%q' "$act") $io && git rev-parse HEAD >'$STATE/installed/$repo'"
}

# on_github <dir>: the `origin` of this git folder is a GitHub repo. A folder
# with none (never pushed, or fetched from some other place) is not part of
# the setup: a new PC could not fetch it, so no PC installs it.
on_github() { [[ "$(git -C "$1" remote get-url origin 2>/dev/null)" == *github.com[:/]* ]]; }

# setup/repos.conf holds one line a repo; a cloned repo with no line gets
# its dependencies only.
stage_install() {
    local conf repo needs check act dir
    local -A seen=()
    local -a no_github=()
    # Installers unpack big downloads in the temp folder (the Godot export
    # templates: 3 GB). /tmp is RAM, and on a small PC that fills it: for
    # this stage the temp folder is on the disk.
    if ((DRY == 0)); then
        mkdir -p "$STATE/installed"
        export TMPDIR="$STATE/tmp"
        rm -rf "$TMPDIR"
        mkdir -p "$TMPDIR"
        # npm from pacman keeps global tools in /usr, where only root writes:
        # an installer that runs `npm install -g` gets ~/.local instead.
        [[ -w "$(npm config get prefix 2>/dev/null)/lib/node_modules" ]] || export npm_config_prefix="$HOME/.local"
    fi
    declare -F home_layout >/dev/null || part run_all_home
    home_layout
    # The units of todoImplementer start uv by this path; pacman has it in /usr/bin.
    step "uv at ~/.local/bin/uv" '[[ -x ~/.local/bin/uv ]]' \
        'mkdir -p ~/.local/bin && ln -s "$(command -v uv)" ~/.local/bin/uv'
    # One key signs the logs of every lock (screen-locker and the guards).
    step "key that signs the lock logs" '[[ -r /etc/workout-locker/hmac.key ]]' \
        'as_root install -d -m 755 /etc/workout-locker && head -c 32 /dev/urandom | as_root install -m 644 /dev/stdin /etc/workout-locker/hmac.key'
    conf="$(setup_file repos.conf 2>/dev/null)"
    [[ -n "$conf" ]] || { failed "no setup/repos.conf: not on this PC and not fetched from GitHub"; return 0; }
    while IFS='|' read -r repo needs check act; do
        repo="${repo// /}"; needs="${needs// /}"
        [[ -n "$repo" && "$repo" != \#* ]] || continue
        check="${check#"${check%%[![:space:]]*}"}"; check="${check%"${check##*[![:space:]]}"}"
        act="${act#"${act%%[![:space:]]*}"}"; act="${act%"${act##*[![:space:]]}"}"
        seen[$repo]=1
        dir="$(repo_dir "$repo")"
        [[ ! -d "$dir/.git" ]] || on_github "$dir" || { say "  skip     $repo (no GitHub repo)"; continue; }
        install_repo "$repo" "$needs" "$check" "$act"
    done <<<"$conf"
    for dir in "$SRC"/*/; do
        repo="$(basename "$dir")"
        [[ -d "$dir/.git" && -z "${seen[$repo]:-}" ]] || continue
        on_github "$dir" || { no_github+=("$repo"); continue; }
        install_repo "$repo" - - auto
    done
    # A dry run: the repos it would clone that have no line.
    while read -r dir; do
        [[ "$dir" != "$SRC"/* || -n "${seen[${dir##*/}]:-}" ]] || install_repo "${dir##*/}" - - auto
    done < <(printf '%s\n' "${!TO_CLONE[@]}" | sort)
    # On the main PC the work is done: its folders move by hand.
    [[ "$ROLE" == main ]] || step "repos-follow timer" \
        'systemctl --user is-enabled repos-follow.timer' "bash '$SELF_REPO/bin/install_repos_follow.sh'"
    ((${#no_github[@]} == 0)) || say "  skip     ${#no_github[@]} folders with no GitHub repo: ${no_github[*]}"
    if ((DRY == 0)); then
        rm -rf "$TMPDIR"
        unset TMPDIR
    fi
}

stage_verify() {
    declare -F sync_turn >/dev/null || part run_all_sync
    sync_turn
    step "no failed system unit" '[[ -z "$(systemctl --failed --no-legend --plain)" ]]' 'false'
    step "no failed user unit" '[[ -z "$(systemctl --user --failed --no-legend --plain)" ]]' 'false'
    step "1 GB of memory is free to use" '(( $(awk "/^MemAvailable:/{print \$2}" /proc/meminfo) > 1000000 ))' 'false'
    step "10 GB of disk is free" '(( $(df --output=avail -k / | tail -1) > 10000000 ))' 'false'
}
