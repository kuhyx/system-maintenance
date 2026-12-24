#!/bin/bash

# ============================================================================
# Set up a whole Arch PC: the system tuning for its hardware, the packages,
# every repo and what each repo installs. One pasted line:
#
#   curl -fsSL https://raw.githubusercontent.com/kuhyx/system-maintenance/main/run_all.sh | bash
#
# Every step first checks what is there and acts only on what is missing, so
# a second run is cheap and a half-done run can be run again. In a terminal
# the GitHub and the Claude sign-in start by themselves, and the run goes on.
#
#   run_all.sh                 all stages, in order
#   run_all.sh tune verify     only the named stages
#   run_all.sh --dry-run       change nothing; say what is missing
#   run_all.sh --list          name the stages
#
# Stages: disk base repos tune packages install verify
# (disk is in setup/run_all_disk.sh, the last four in setup/run_all_stages.sh)
#
# On the Arch USB stick (as root, after `iwctl` for Wi-Fi) the same line
# installs Arch first: it asks which disk to erase and for a password, and
# the rest of the setup runs by itself at the first login. Settings, all
# optional: RUN_ALL_WIPE_DISK=/dev/sda (do not ask), RUN_ALL_PASSWORD,
# RUN_ALL_USER, RUN_ALL_HOSTNAME, RUN_ALL_TIMEZONE, RUN_ALL_KEYMAP,
# RUN_ALL_ROLE=main (this PC also runs the one-account services).
# ============================================================================

# The check and do commands are strings that step() evals later (SC2016), and
# some variables set here are read by the parts in setup/ (SC2034).
# shellcheck disable=SC2016,SC2034
set -uo pipefail

readonly OWNER="${RUN_ALL_OWNER:-kuhyx}"
readonly SRC="${RUN_ALL_SRC:-$HOME/src}"
readonly SELF_REPO="$SRC/system-maintenance"
readonly STATE="${XDG_STATE_HOME:-$HOME/.local/state}/run_all"
readonly SELF_URL="${RUN_ALL_URL:-https://raw.githubusercontent.com/$OWNER/system-maintenance/main/run_all.sh}"
readonly TARGET="${RUN_ALL_TARGET:-/mnt}"
readonly NEW_USER="${RUN_ALL_USER:-kuhy}"
# The folder this script is in. Piped into bash it has none.
HERE=/nonexistent
[[ ! -f "${BASH_SOURCE[0]:-}" ]] || HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly HERE
readonly ALL_STAGES=(disk base repos tune packages install verify)
ROLE="${RUN_ALL_ROLE:-extra}"
DRY=0
REBOOT=0
N_OK=0 N_DONE=0 N_MISSING=0 N_FAILED=0
FAILED=()
TURNS=()
# What a dry run would clone: the install stage reads it, to say what this PC
# would install once the repos are here.
declare -gA TO_CLONE=()
# What the installers put in ~/.local/bin (claude, uv tools) must be found.
[[ ":$PATH:" == *":$HOME/.local/bin:"* ]] || PATH="$HOME/.local/bin:$PATH"
# /usr/local/bin before /usr/bin: over ssh it is absent or later, and the
# health check of an installer wants the pacman wrapper there (Yoga, 12-23).
local_bin_first() {
    local p=":$1:"
    if [[ "$p" == *":/usr/bin:"* && "${p%%:/usr/bin:*}:" != *":/usr/local/bin:"* ]]; then
        p="${p//:\/usr\/local\/bin:/:}"
        p="${p/:\/usr\/bin:/:/usr/local/bin:/usr/bin:}"
    fi
    p="${p#:}"
    printf '%s' "${p%:}"
}
PATH="$(local_bin_first "$PATH")"

say() { printf '%s\n' "$*"; }
failed() { N_FAILED=$((N_FAILED + 1)); FAILED+=("$1"); say "  FAILED   $1"; }
as_root() { if ((EUID == 0)); then "$@"; else sudo "$@"; fi; }
# turn <what> <command>: only the owner can do this one (a login, an answer).
turn() { TURNS+=("$1: $2"); say "  you      $1: $2"; }
# A person sits at a terminal, so an installer may ask its questions.
has_tty() { [[ -t 1 ]] && { : </dev/tty; } 2>/dev/null; }
# sign_in <what is missing> <check> <command> <command to type later>: a
# sign-in only the owner can do. At a terminal it starts here and now, so this
# same run goes on with it (Ctrl-C skips it); else it is a turn of the owner.
sign_in() {
    local what="$1" check="$2" act="$3" later="$4"
    ! eval "$check" >/dev/null 2>&1 || return 0
    if ((!DRY)) && has_tty; then
        say "  you      $what: the sign-in starts now (Ctrl-C skips it)"
        trap : INT
        eval "$act" </dev/tty >/dev/tty 2>&1
        trap - INT
        if eval "$check" >/dev/null 2>&1; then
            N_DONE=$((N_DONE + 1)); say "  done     signed in: ${later%% *}"; return 0
        fi
    fi
    turn "$what" "$later"
}
# This is the Arch USB stick, not an installed system.
on_stick() { [[ -d /run/archiso ]]; }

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
    printf '\n##### %s %s\n' "$(date +%T)" "$label" >>"$STATE/run.log"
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
    step "claude CLI" '[[ -x ~/.local/bin/claude ]]' 'curl -fsSL https://claude.ai/install.sh | bash'
    # setup-git: git itself must use the sign-in, or a private clone fails.
    # It goes first, so gh has one question less to ask.
    sign_in "gh is not signed in (private repos are skipped)" 'gh auth status' \
        'gh auth setup-git -h github.com --force && gh auth login -h github.com -p https -w' "gh auth login"
    sign_in "Claude is not signed in (the guards grade with it)" '[[ -s ~/.claude/.credentials.json ]]' \
        'claude auth login' "claude"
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

# clone_repo <url> <dir>: git clone, also into a folder that holds files
# already (~/.claude, once claude has been started: git clone refuses it).
# The files of the repo win; a file they replace is kept in $STATE/replaced.
clone_repo() {
    local url="$1" dir="$2" tmp keep
    [[ -n "$(ls -A "$dir" 2>/dev/null)" ]] || { git clone -q "$url" "$dir"; return; }
    tmp="$(mktemp -d "$STATE/clone.XXXXXX")" || return 1
    keep="$STATE/replaced/$(basename "$dir")"
    git clone -q --no-checkout "$url" "$tmp/repo" && mv "$tmp/repo/.git" "$dir/.git"
    rm -rf "$tmp"
    # With no .git of its own, git would act on a repo around this folder.
    [[ -d "$dir/.git" ]] || return 1
    if git -C "$dir" reset -q && mkdir -p "$keep" &&
        git -C "$dir" diff --name-only --diff-filter=M -z | (cd "$dir" && xargs -0 -r cp --parents -t "$keep") &&
        git -C "$dir" reset -q --hard; then
        rmdir "$keep" 2>/dev/null || say "kept what the repo replaced: $keep"
        return 0
    fi
    rm -rf "$dir/.git"
    return 1
}

stage_repos() {
    ((DRY)) || mkdir -p "$SRC"
    local name dir names here=()
    if ! names="$(list_repos)"; then
        # A dry run on a bare Arch: python comes with the base stage.
        if ((DRY)) && ! type -P python3 >/dev/null; then
            N_MISSING=$((N_MISSING + 1))
            say "  missing  the repos of $OWNER (listing them needs python, which the base stage installs)"
        else
            failed "could not list the repos of $OWNER"
        fi
        return 0
    fi
    while read -r name; do
        [[ -n "$name" ]] || continue
        dir="$(repo_dir "$name")"
        [[ ! -d "$dir/.git" ]] || here+=("$dir")
        step "repo $name" "[[ -d '$dir/.git' ]]" "clone_repo 'https://github.com/$OWNER/$name' '$dir'"
        ((DRY == 0)) || [[ -d "$dir" ]] || TO_CLONE[$dir]=1
    done <<<"$names"
    # A repo that was here before this run gets what was pushed since: the
    # clone of this repo too, so the stages below run the code of today.
    ((DRY == 0 && ${#here[@]})) || return 0
    declare -F pull_repos >/dev/null || part run_all_pull
    if declare -F pull_repos >/dev/null; then
        pull_repos "${here[@]}"
    else
        say "  note     the repos that were here stay as they are: could not load setup/run_all_pull.sh"
    fi
}

# The stages after repos live in setup/: they need the repos on disk anyway,
# and the disk stage is only for the USB stick.
stage_part() {
    case "$1" in
        disk) printf run_all_disk ;;
        tune | packages | install | verify) printf run_all_stages ;;
    esac
}

# part <name>: load setup/<name>.sh from next to this script, else from the
# cloned repo, else from GitHub (the pasted line, the USB stick).
part() {
    local f
    for f in "$HERE/setup/$1.sh" "$SELF_REPO/setup/$1.sh"; do
        [[ -r "$f" ]] || continue
        # shellcheck disable=SC1090
        source "$f"
        return
    done
    # shellcheck disable=SC1090
    source <(curl -fsSL "${SELF_URL%/*}/setup/$1.sh")
}

# setup_file <name>: print the list setup/<name>, from the same three places.
# A dry run on a new PC has no repo on disk yet and still reads the lists.
setup_file() {
    local f got=''
    for f in "$HERE/setup/$1" "$SELF_REPO/setup/$1"; do
        [[ -r "$f" ]] || continue
        cat "$f"
        got=1
        break
    done
    [[ -n "$got" ]] || curl -fsSL "${SELF_URL%/*}/setup/$1" || return
    # This repo is public: a line that names a private project is in ~/.claude.
    f="$HOME/.claude/setup/$1"
    [[ ! -r "$f" ]] || cat "$f"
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
        if on_stick; then stages=(disk); else stages=("${ALL_STAGES[@]}"); fi
    fi
    for arg in "${stages[@]}"; do
        [[ " ${ALL_STAGES[*]} " == *" $arg "* ]] || { say "no such stage: $arg"; return 2; }
    done
    ((DRY)) || mkdir -p "$STATE"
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
        say "== $arg"
        declare -F "stage_$arg" >/dev/null || part "$(stage_part "$arg")"
        if declare -F "stage_$arg" >/dev/null; then
            "stage_$arg"
        else
            failed "$arg: could not load setup/$(stage_part "$arg").sh"
        fi
    done
    say "== summary: $N_OK already there, $N_DONE set up, $N_MISSING missing, $N_FAILED failed, ${#TURNS[@]} wait for you"
    ((REBOOT == 0)) || say "   reboot this PC, then run this again: some steps wait for the new kernel"
    if ((${#TURNS[@]})); then
        printf '   your turn: %s\n' "${TURNS[@]}"
        say "   then run this again: it does only what is left"
    fi
    ((N_FAILED == 0)) || { printf '   failed: %s\n' "${FAILED[@]}"; return 1; }
}

# Sourced (by the tests): define everything, run nothing.
if ! (return 0 2>/dev/null); then main "$@"; fi
