#!/bin/bash

# What the repos stage of run_all.sh does for a repo that is on the PC
# already: it gets what was pushed since. run_all.sh loads this file; it does
# nothing by itself.
# shellcheck disable=SC2154

# follow_rewrite <dir>: move to a branch that was rewritten on GitHub. Only when
# the commit here is one that GitHub had (the fork point is the commit itself),
# so no work is lost; --keep stops at a changed file that the move would touch.
follow_rewrite() {
    local head
    head="$(git -C "$1" rev-parse HEAD)" &&
        ! git -C "$1" merge-base --is-ancestor HEAD '@{u}' &&
        [[ "$(git -C "$1" merge-base --fork-point '@{u}' HEAD)" == "$head" ]] &&
        git -C "$1" reset -q --keep '@{u}'
}

# pull_repos <dir>...: move each repo forward to what its branch has on
# GitHub. On the Yoga, 2026-12-23: a fix to book-guard (no 20 GB model on an
# 8 GB PC) was pushed before 08:42, the run of 08:46 still installed the
# commit before it and pulled qwen3:32b, because a run cloned a repo once and
# never asked again. The same went for setup/*.sh of this repo, which
# run_all.sh loads from the clone.
# Only a fast-forward: a repo with commits of its own, or with a changed file
# that the news would replace, stays as it is and is named in a note. One more
# case moves: the branch was rewritten on GitHub (kuhy, 2026-12-24: a name
# erased from seven histories) and this PC has only what GitHub had before.
# The asking runs for 8 repos at a time, each for 120 s at most, and never waits
# for a password.
pull_repos() {
    local dir name old new lost="$STATE/pull.lost" kept=() loose=()
    (($#)) || return 0
    printf '\n##### %s repos: what was pushed since\n' "$(date +%T)" >>"$STATE/run.log"
    : >"$lost"
    # shellcheck disable=SC2016  # sh expands $0 and $1, not this shell
    printf '%s\0' "$@" | GIT_TERMINAL_PROMPT=0 xargs -0 -r -n 1 -P 8 sh -c \
        'timeout 120 git -C "$1" fetch -q || echo "${1##*/}" >>"$0"' "$lost" >>"$STATE/run.log" 2>&1
    for dir in "$@"; do
        name="${dir##*/}"
        new="$(git -C "$dir" rev-parse -q --verify '@{u}' 2>/dev/null)" || { loose+=("$name"); continue; }
        # Nothing new: the repo has it all, with or without commits of its own.
        ! git -C "$dir" merge-base --is-ancestor "$new" HEAD 2>/dev/null || continue
        old="$(git -C "$dir" rev-parse --short HEAD 2>/dev/null)"
        if git -C "$dir" merge -q --ff-only '@{u}' >>"$STATE/run.log" 2>&1; then
            N_DONE=$((N_DONE + 1)); say "  done     repo $name up to date ($old -> ${new:0:7})"
        elif follow_rewrite "$dir" >>"$STATE/run.log" 2>&1; then
            N_DONE=$((N_DONE + 1)); say "  done     repo $name up to date, its history was rewritten ($old -> ${new:0:7})"
        else
            kept+=("$name")
        fi
    done
    ((${#kept[@]} == 0)) ||
        say "  note     not moved forward, they have commits or changed files of their own (see $STATE/run.log): ${kept[*]}"
    ((${#loose[@]} == 0)) || say "  note     not on a branch that GitHub has, left as they are: ${loose[*]}"
    [[ ! -s "$lost" ]] || say "  note     GitHub gave no news for (see $STATE/run.log): $(sort "$lost" | paste -sd' ')"
    rm -f -- "$lost"
}
