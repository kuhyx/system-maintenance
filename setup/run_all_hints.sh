#!/bin/bash

# What run_all.sh tells the owner about a file that an installer waits for.
# setup/run_all_stages.sh loads this file; it does nothing by itself.
# shellcheck disable=SC2154

# How the owner makes a file that an installer waits for.
file_hint() {
    case "$1" in
        .config/crdt-sync/*) printf 'copy ~/.config/crdt-sync from the main PC' ;;
        */firebase_auth.json) printf 'cd %s/utils/crdt-sync && python3 -m tool.seed_session --help' "$SRC" ;;
        # Not the file itself: a copy would make this PC a second main PC.
        .config/failover/role) printf 'copy ~/.config/failover/key from the main PC, then: bash %s/system-maintenance/setup/failover_install.sh' "$SRC" ;;
        */signal-bot/.env) printf 'cd %s/signal-bot && bash scripts/register_bot.sh' "$SRC" ;;
        *) printf 'make it, or copy it from the main PC' ;;
    esac
}
