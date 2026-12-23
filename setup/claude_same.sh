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
