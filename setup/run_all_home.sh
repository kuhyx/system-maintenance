#!/bin/bash

# The layout of ~ that the main PC has, for the install stage of run_all.sh.
# setup/run_all_stages.sh loads this file; it does nothing by itself.
# shellcheck disable=SC2154

# home_layout: the env block of ~/.zshenv (where Go, Flutter and the Android
# SDK keep their files) and the XDG folders. Only the one-time migration of
# the main PC wrote them, so a PC set up here had neither: on the Yoga,
# 2026-12-23, the Flutter build of this very script made ~/fvm, and each
# XDG folder was ~ itself. First in the stage, and the block is read at
# once: no shell of this run has it, and the builds below need it.
home_layout() {
    local tool="$SRC/system-maintenance/bin/home_tidy.py"
    step "home layout (the env block of ~/.zshenv, the XDG folders)" \
        "python3 '$tool' layout --check" "python3 '$tool' layout"
    [[ -r "$HOME/.zshenv" ]] || return 0
    # shellcheck disable=SC1090
    source <(sed -n '/^# >>> home-tidy >>>$/,/^# <<< home-tidy <<<$/p' "$HOME/.zshenv")
}
