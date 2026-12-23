#!/bin/bash

# ============================================================================
# A PC that is not the main one takes what was pushed to GitHub, each hour.
# The guards run straight from their folder in ~/src (pip install -e). Before
# this, a fix came over only with a new run of run_all.sh: on 2026-12-23 the
# EliteBook worked out an evening one hour shorter than the main PC, and the
# fix sat on GitHub.
#
# 1. Each repo in ~/src moves forward by pull_repos (setup/run_all_pull.sh):
#    only a fast-forward, a repo with work of its own stays as it is.
# 2. When the news of a repo has a pinned package, a unit file or an installer
#    in it, its line in setup/repos.conf runs again. The pull alone would
#    leave new code with old packages.
# Nobody types a password here. An installer that needs one fails, and one
# message on the desktop names what waits, once for each change.
#
# Usage: bin/repos-follow.sh    (the repos-follow user timer runs it)
# Log:   ~/.local/state/run_all/run.log, and the journal of repos-follow.
# ============================================================================

# shellcheck source=run_all.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/run_all.sh"

# With a change in one of these the pull is not enough.
readonly INSTALLER_FILES='(^|/)(install[^/]*\.sh|[^/]+\.(service|timer|path|socket))$|^requirements[^/]*\.txt$|^claude_setup/files/'
readonly FOLLOWED="$STATE/followed"

# needs_installer <dir> <commit>: the news since <commit> is more than code.
needs_installer() {
    local files
    # A commit that is gone here (a rewritten branch) says nothing: install.
    files="$(git -C "$1" diff --name-only "$2" HEAD 2>/dev/null)" || return 0
    [[ -n "$files" ]] || return 1
    # Root has copies of files in bin/ and systemd/; its line compares them.
    [[ "$1" != "$SELF_REPO" ]] || return 0
    ! grep -E "$INSTALLER_FILES" >/dev/null <<<"$files" || return 0
    # Each release changes the version line of pyproject.toml: that is no news.
    git -C "$1" diff -U0 "$2" HEAD -- pyproject.toml | grep -E '^[+-][^+-]' |
        grep -vE '^[+-]version *=' >/dev/null
}

# install_news <dir>: run the line of this repo in setup/repos.conf, when what
# came since the last time asks for it.
install_news() {
    local dir="$1" name="${1##*/}" line old needs check act
    # The commit this script saw last, else the one run_all.sh installed.
    old="$(cat "$FOLLOWED/$name" 2>/dev/null || cat "$STATE/installed/$name" 2>/dev/null)"
    line="$(setup_file repos.conf | grep -E "^$name +\|")" || line=''
    if [[ -n "$old" && -n "$line" ]] && needs_installer "$dir" "$old"; then
        IFS='|' read -r _ needs check act <<<"$line"
        read -r check <<<"$check"
        read -r act <<<"$act"
        [[ "$act" == auto ]] || install_repo "$name" "${needs// /}" "$check" "$act"
    fi
    git -C "$dir" rev-parse HEAD >"$FOLLOWED/$name"
}

# show_waiting <text>: a message that stays. The main PC has no notification
# service on purpose, and a list that all PCs share can take it off this one:
# then a bar at the edge of the screen says it. It takes no focus, and its
# button opens a terminal. A unit of its own keeps it after this script ends.
show_waiting() {
    local run="bash $SELF_REPO/run_all.sh install"
    notify-send -t 0 "Updates wait for you" "$1"$'\n'"In a terminal: $run" 2>/dev/null && return 0
    systemctl --user stop repos-follow-bar.service 2>/dev/null
    systemd-run --user --collect --quiet --unit=repos-follow-bar i3-nagbar -t warning \
        -m "Updates wait for you: ${1:0:160}" -b "Run them" "$run; read -rp 'Enter closes this.'" ||
        say "no way to show this on the screen"
}

follow() {
    local dir wait
    local -a dirs=()
    mkdir -p "$STATE/installed" "$FOLLOWED"
    for dir in "$SRC"/* "$HOME/.claude"; do
        [[ -d "$dir/.git" ]] || continue
        [[ "$(git -C "$dir" remote get-url origin 2>/dev/null)" == *[:/]"$OWNER"/* ]] || continue
        dirs+=("$dir")
    done
    ((${#dirs[@]})) || { say "no repo of $OWNER in $SRC"; return 0; }
    detect_hardware
    part run_all_pull
    pull_repos "${dirs[@]}"
    part run_all_stages # after the pull: the code of today
    for dir in "${dirs[@]}"; do install_news "$dir"; done
    # The laptop has the services of the main PC, stopped: they must be ready
    # to start there in the version that was pushed.
    [[ "$(cat "$HOME/.config/failover/role" 2>/dev/null)" != standby ]] ||
        step "programs of the failover" "bash '$SELF_REPO/setup/failover_install.sh' fresh" \
            "bash '$SELF_REPO/setup/failover_install.sh' refresh"
    say "$N_DONE done, $N_FAILED failed, ${#TURNS[@]} wait for the owner"
    ((N_FAILED + ${#TURNS[@]})) || return 0
    wait="$(printf '%s\n' "${FAILED[@]}" "${TURNS[@]}" | sed '/^$/d')"
    say "$wait"
    show_waiting "${wait//$'\n'/; }"
}

if ! (return 0 2>/dev/null); then follow; fi
