#!/bin/bash

# ============================================================================
# Copy this PC's GitHub and Claude sign-ins to the PC the door let in.
# kuhy allowed the copy on 2026-12-22 and asked that nothing leaks. So:
#
#   - a secret moves only through a pipe into ssh. It is never an argument
#     (ps shows those), never in a variable, never in a file on this PC and
#     never printed: this script prints account names and "copied", no more
#   - ssh goes through `yoga_door.py ssh`: the host key the door pinned, or
#     nothing. A PC that is not paired gets nothing
#   - on the new PC each sign-in lands in a file only its user can read
#   - of ~/.claude/.credentials.json only the Claude sign-in is sent, not
#     the sign-ins of the MCP servers
#
# The new PC needs `gh` first: run `run_all.sh base` there before this.
#
# Usage:  setup/yoga_signin_copy.sh
# Tests set YOGA_GH (a gh to ask for the token) and YOGA_CLAUDE_CREDS.
# ============================================================================

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly HERE
readonly GH="${YOGA_GH:-gh}"
readonly CREDS="${YOGA_CLAUDE_CREDS:-$HOME/.claude/.credentials.json}"

die() {
    printf 'yoga-signin-copy: %s\n' "$*" >&2
    exit 1
}

# y <command>: run it on the paired PC.
y() { python3 "$HERE/yoga_door.py" ssh -- "$@"; }

copy_github() {
    "$GH" auth status -h github.com >/dev/null 2>&1 || die "this PC is not signed in to GitHub (gh auth login)"
    y 'command -v gh >/dev/null' || die "the new PC has no gh yet: run 'run_all.sh base' there first"
    # setup-git: git itself must use the sign-in, or a private clone fails.
    # --insecure-storage is gh's name for "in its own file" (hosts.yml, mode
    # 600), where this PC keeps it too. Without it gh picks the keyring, and
    # that is shut after a reboot until someone logs in at the screen: on the
    # Yoga, 2026-12-23, gh was signed in at 07:30 and "The token in default is
    # invalid" after the reboot at 08:18, so run_all.sh listed no repos.
    "$GH" auth token -h github.com |
        y 'gh auth login -h github.com -p https --with-token --insecure-storage && gh auth setup-git -h github.com' ||
        die "the GitHub sign-in did not land on the new PC"
    y 'gh auth status -h github.com >/dev/null 2>&1' || die "gh on the new PC says it is not signed in"
    # shellcheck disable=SC2016  # the new PC expands these, not this one
    y 'f="${GH_CONFIG_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/gh}/hosts.yml"; [ "$(stat -c %a "$f")" = 600 ] && grep -q "oauth_token:" "$f"' ||
        die "the GitHub sign-in on the new PC is not in a file only its user can read (a reboot would lose it)"
    printf 'GitHub sign-in copied: the new PC is signed in as %s\n' "$(y 'gh api user -q .login' 2>/dev/null || echo '(name not read)')"
}

copy_claude() {
    [[ -s "$CREDS" ]] || die "this PC has no Claude sign-in ($CREDS)"
    # Only the claudeAiOauth part, written under umask 077 and moved into place.
    python3 -c '
import json, sys
with open(sys.argv[1], encoding="utf-8") as f:
    json.dump({"claudeAiOauth": json.load(f)["claudeAiOauth"]}, sys.stdout)
' "$CREDS" |
        y 'umask 077 && mkdir -p ~/.claude && cat >~/.claude/.credentials.json.new && [ -s ~/.claude/.credentials.json.new ] && mv -f ~/.claude/.credentials.json.new ~/.claude/.credentials.json' ||
        die "the Claude sign-in did not land on the new PC"
    [[ "$(y 'stat -c %a ~/.claude/.credentials.json')" == 600 ]] || die "the Claude sign-in on the new PC is not mode 600"
    echo "Claude sign-in copied: ~/.claude/.credentials.json on the new PC, mode 600"
}

main() {
    y true || die "cannot reach the paired PC over the pinned ssh"
    copy_github
    copy_claude
}

main "$@"
