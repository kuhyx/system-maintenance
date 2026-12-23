#!/bin/bash

# What the verify stage of run_all.sh says about the sync account that the
# guards share. setup/run_all_stages.sh loads this file; it does nothing by
# itself.
# shellcheck disable=SC2016,SC2154

# This PC has no guards (no sync library), or some app here holds a session.
# A session file that is there may still be a dead one: the unit of its app
# then fails, and the verify stage names it.
sync_signed_in() { [[ ! -d "$SRC/utils/crdt-sync" ]] || compgen -G "$HOME/.config/*/firebase_auth.json" >/dev/null; }

# sync_turn: a PC that has the guards and no session works on its own data
# alone, and no installer fails for it. On the Yoga, 2026-12-23: the run said
# nothing, and the LeetCode lock came up at the login while the main PC knew
# that the morning session was done. The account takes a Google sign-in only,
# in a browser, so this is a turn of the owner. The id is that of the
# project's Web client (utils/crdt-sync tool/refresh_oauth_secret.sh has it).
sync_turn() {
    sync_signed_in ||
        turn "the sync account has no session on this PC (each guard here works on this PC's data alone)" \
            "copy ~/.config/crdt-sync from the main PC, then: cd $SRC/utils/crdt-sync && "'python3 -m tool.seed_session --client-id 845446124781-prdoherj0v64vc6egvvcp3l0693khaur.apps.googleusercontent.com --client-secret "$(cat ~/.config/crdt-sync/oauth_client_secret)"'
}
