#!/bin/bash

# ============================================================================
# Claude Code on this PC works as on the main PC. setup/repos.conf runs this
# in the folder of cc-token-lens.
#
# EliteBook, 2026-12-23: ~/.claude came over from GitHub, but its settings name
# 296 paths under /home/kuhy, and the user there is kuchy: no hook could run.
# The installer of cc-token-lens then wrote that PC's own paths into the
# settings, which are in git, and the hook that pushes ~/.claude after each
# turn would have sent them to the main PC, where Claude would not connect.
#
# 1. /home/kuhy is a link to the home folder when the user has another name.
# 2. cc-token-lens installs with that name as HOME, so it writes the same
#    paths as on the main PC. Its "continue" files are left out: ~/.claude has
#    newer ones in git.
# 3. What the installer changed in a file that is in git goes back.
# 4. The copies it adds are hidden from git here, so that no push takes them.
# 5. The settings name /var/disktmp as the temp folder: without it Claude does
#    not start at all.
# 6. ~/.claude gets its git hooks, and Claude the two MCP servers of the main
#    PC that live in ~/.claude.json, which is not in git.
# 7. ruff, which the hooks call.
# 8. ~/.zshenv takes the proxy of Claude Code away from the commands it starts:
#    they do not trust its certificate for api.anthropic.com.
#
# Signing in stays with the owner: `claude auth login`, once per PC. A copy of
# the main PC's sign-in would sign one of the two out.
# ============================================================================

set -euo pipefail

readonly NAMED_HOME="${CLAUDE_NAMED_HOME:-/home/kuhy}"

# The main PC runs the scripts of cc-token-lens straight from the repo.
[[ "${RUN_ALL_ROLE:-}" != main ]] || exec sh install.sh

if [[ ! -e "$NAMED_HOME" ]]; then
    sudo ln -s "$(basename "$HOME")" "$NAMED_HOME"
fi
[[ "$NAMED_HOME" -ef "$HOME" ]] || {
    echo "claude_same: $NAMED_HOME is not the home folder of this user" >&2
    exit 1
}
export HOME="$NAMED_HOME"
export PATH="$HOME/.local/bin:$PATH"
command -v claude >/dev/null || curl -fsSL https://claude.ai/install.sh | bash
mkdir -p "$HOME/.local/bin"
ln -sfn "$PWD/cc-token-lens" "$HOME/.local/bin/cc-token-lens"

own() { git -C "$HOME/.claude" diff --name-only; }
before="$(own)"
./cc-token-lens setup install --skip continue --yes
own | grep -vxF -- "$before" | while read -r file; do
    [[ -z "$file" ]] || git -C "$HOME/.claude" checkout -q -- "$file"
done
hidden="$(git -C "$HOME/.claude" rev-parse --absolute-git-dir)/info/exclude"
mkdir -p "${hidden%/*}"
for file in claude_setup/files/cc_{strip,guard}*.py; do
    for folder in hooks scripts; do
        line="/$folder/$(basename "$file")"
        grep -qxF -- "$line" "$hidden" 2>/dev/null || echo "$line" >>"$hidden"
    done
done

if ! grep -qF 'http://127.0.0.1:47823' "$HOME/.zshenv" 2>/dev/null; then
    cat >>"$HOME/.zshenv" <<'EOF'

# Claude Code reaches cc_strip_proxy by HTTPS_PROXY (set in ~/.claude/settings.json) and hands it on to every command
# it starts. Those go straight: only Claude Code trusts the proxy's certificate for api.anthropic.com.
[[ ${HTTPS_PROXY:-} == http://127.0.0.1:47823 ]] && unset HTTPS_PROXY NO_PROXY
:
EOF
fi

settings="$HOME/.claude/settings.json"
# "d", not "D": a restart keeps the files, the sessions that come back need them.
readonly TMP_RULE='d /var/disktmp 1777 root root 10d'
tmp_conf="${TMPFILES_CONF_DIR:-/etc/tmpfiles.d}/disktmp.conf"
if grep -q '"/var/disktmp"' "$settings" && ! { [[ -d /var/disktmp ]] && grep -qxF "$TMP_RULE" "$tmp_conf"; } 2>/dev/null; then
    echo "$TMP_RULE" | sudo tee "$tmp_conf" >/dev/null
    sudo systemd-tmpfiles --create "$tmp_conf"
fi

if [[ -f "$HOME/.claude/.pre-commit-config.yaml" ]]; then
    (cd "$HOME/.claude" && pre-commit install --hook-type pre-commit --hook-type commit-msg >/dev/null)
fi

# has_server <name>: Claude knows this MCP server for each folder.
has_server() {
    python3 -c 'import json, sys; sys.exit(sys.argv[2] not in json.load(open(sys.argv[1])).get("mcpServers", {}))' \
        "$HOME/.claude.json" "$1" 2>/dev/null
}
peer=../todoImplementer/mcp/setup_mcp.sh
if [[ -f "$peer" ]] && ! has_server peer; then
    bash "$peer" >/dev/null
    claude mcp add --scope user peer -- "$HOME/.venvs/todoimpl-mcp/bin/python" -m todoimpl_mcp.peer_server
fi
has_server infakt || claude mcp add --scope user --transport http infakt https://mcp.infakt.pl/mcp

command -v ruff >/dev/null || uv tool install --quiet ruff
