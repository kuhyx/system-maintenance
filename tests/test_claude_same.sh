#!/bin/bash
# setup/claude_same.sh: a PC whose user has another name keeps ~/.claude as it
# is in git, and hides the copies of cc-token-lens from it.
set -euo pipefail
REPO="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fail() { echo "FAIL: $1" >&2; exit 1; }

mkdir -p "$T/kuchy/.claude/scripts" "$T/bin" "$T/lens/claude_setup/files"
printf '#!/bin/sh\nexec "$@"\n' >"$T/bin/sudo"
printf '#!/bin/sh\necho "$*" >>"$HOME/claude_calls"\n' >"$T/bin/claude"
printf '#!/bin/sh\n' | tee "$T/bin/ruff" >"$T/bin/systemd-tmpfiles"
touch "$T/lens/claude_setup/files/cc_strip_ctl.py" "$T/lens/claude_setup/files/cc_asks.py"
cat >"$T/lens/cc-token-lens" <<'X'
#!/bin/sh
echo "$*" >"$HOME/args"
echo "ca=$HOME/trust.pem" >"$HOME/.claude/settings.json"
echo new >"$HOME/.claude/scripts/cc_strip_ctl.py"
X
chmod +x "$T"/bin/* "$T/lens/cc-token-lens"
export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_SYSTEM=/dev/null
git config --global user.email t@t; git config --global user.name t
cd "$T/kuchy/.claude"
git init -q; echo "ca = $T/kuhy/trust.pem, TMPDIR = \"/var/disktmp\"" >settings.json; echo mine >own; git add .; git commit -qm x
echo "work of the owner" >own

cd "$T/lens"
mkdir "$T/tmpfiles.d"; echo 'D /var/disktmp 1777 root root 10d' >"$T/tmpfiles.d/disktmp.conf"
run() { TMPFILES_CONF_DIR="$T/tmpfiles.d" HOME="$T/kuchy" CLAUDE_NAMED_HOME="$T/kuhy" PATH="$T/bin:$PATH" bash "$REPO/setup/claude_same.sh"; }
run; run
[[ "$(readlink "$T/kuhy")" == kuchy ]] || fail "no link to the home folder"
[[ "$(git -C "$T/kuchy/.claude" status --porcelain)" == " M own" ]] ||
    fail "git sees more than the owner's own change: $(git -C "$T/kuchy/.claude" status --porcelain)"
[[ "$(cat "$T/kuchy/.claude/own")" == "work of the owner" ]] || fail "the owner's change is gone"
grep -q -- "--skip continue" "$T/kuchy/args" || fail "the files that ~/.claude has in git are not left out"
[[ "$(grep -c cc_strip_ctl "$T/kuchy/.claude/.git/info/exclude")" == 2 ]] || fail "a second run adds lines again"
[[ "$(grep -c 'unset HTTPS_PROXY' "$T/kuchy/.zshenv")" == 1 ]] || fail "the proxy rule is not in .zshenv once"
seen() { HTTPS_PROXY="$1" bash -c '. "$0"; echo "${HTTPS_PROXY:-none}"' "$T/kuchy/.zshenv"; }
[[ "$(seen http://127.0.0.1:47823) $(seen http://other:1)" == "none http://other:1" ]] ||
    fail "commands must lose our proxy and keep any other"
grep -q "mcp add .*infakt" "$T/kuchy/claude_calls" || fail "the MCP server of the main PC is not added"
rm "$T/kuchy/claude_calls"; echo '{"mcpServers": {"infakt": {}}}' >"$T/kuchy/.claude.json"; run
[[ ! -e "$T/kuchy/claude_calls" ]] || fail "adds an MCP server that is there"
[[ "$(cat "$T/tmpfiles.d/disktmp.conf")" == "d /var/disktmp 1777 root root 10d" ]] ||
    fail "a restart empties the temp folder; the sessions that come back need their files"
rm "$T/kuhy"; mkdir "$T/kuhy"
! run 2>/dev/null || fail "took the home folder of another user"
echo "ok"
