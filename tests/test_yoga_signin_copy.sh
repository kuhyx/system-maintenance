#!/bin/bash
# Tests for setup/yoga_signin_copy.sh.
#
# kuhy, 2026-12-22: copy this PC's GitHub and Claude sign-ins to the Yoga, "secure
# so they do not leak anywhere". So a secret may move through a pipe into ssh
# and nowhere else: not in a command line, not in the output, and not to a PC
# the door did not pair.
#
# No real ssh and no real sign-in here. A stub `ssh` on PATH writes down its
# arguments and runs the command with another HOME and another PATH: those
# are the new PC. It has its own `gh` and none of the tools of this PC.

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
TARGET="$SCRIPT_DIR/../setup/yoga_signin_copy.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

readonly TOKEN='gho_FAKEfake0123456789TOKENtoken0123'
readonly CLAUDE_SECRET='sk-ant-oat01-FAKE-claude-refresh'
readonly MCP_SECRET='FAKE-mcp-server-secret'

fail() {
	printf 'FAIL: %s\n' "$1" >&2
	exit 1
}

# A new world for each case: this PC's stubs, the door state, the new PC.
setup() {
	rm -rf "${TMP:?}"/*
	local tool
	mkdir -p "$TMP/bin" "$TMP/remote-bin" "$TMP/remote-home" "$TMP/state"
	chmod 700 "$TMP/state"
	for tool in cat grep mkdir mv stat; do
		ln -s "$(command -v "$tool")" "$TMP/remote-bin/$tool"
	done

	# ssh: log the arguments; the last one is the command, run it "there".
	# env -i: the new PC gets none of this PC's environment, as with the real
	# ssh. Without it XDG_CONFIG_HOME of this PC (GitHub's runner sets it)
	# sent the look for gh's file to this PC's own folder.
	cat >"$TMP/bin/ssh" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >>"$TMP/ssh-args"
exec env -i HOME="$TMP/remote-home" PATH="$TMP/remote-bin" "\$BASH" -c "\${*: -1}"
EOF
	# gh on the new PC: keeps what it was given on stdin, like the real one.
	# The token goes to hosts.yml only when asked (--insecure-storage); with
	# no such flag the real one picks the keyring, which a reboot shuts.
	cat >"$TMP/remote-bin/gh" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >>"$HOME/gh-args"
case "$1 $2" in
"auth login")
	cat >"$HOME/gh-token"
	if [[ " $* " == *" --insecure-storage "* ]]; then
		mkdir -p "$HOME/.config/gh"
		(umask 077 && printf 'github.com:\n    oauth_token: %s\n' "$(cat "$HOME/gh-token")" >"$HOME/.config/gh/hosts.yml")
	fi
	;;
"auth status") [[ -s "$HOME/gh-token" ]] ;;
"api user") echo kuhyx ;;
esac
EOF
	# gh on this PC: signed in, and it hands out the token on request.
	cat >"$TMP/bin/gh-here" <<EOF
#!/bin/bash
case "\$1 \$2" in
"auth token") echo '$TOKEN' ;;
"auth status") exit "\${GH_HERE_STATUS:-0}" ;;
esac
EOF
	chmod +x "$TMP/bin/ssh" "$TMP/remote-bin/gh" "$TMP/bin/gh-here"

	printf '{"mcpOAuth": {"x": "%s"}, "claudeAiOauth": {"refreshToken": "%s", "scopes": ["a"]}}\n' \
		"$MCP_SECRET" "$CLAUDE_SECRET" >"$TMP/creds.json"
	echo '{"user": "arch", "host": "192.168.1.50", "port": 22}' >"$TMP/state/paired.json"
	echo '192.168.1.50 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFAKE' >"$TMP/state/known_hosts"
}

# Runs the script; its output lands in $TMP/out, its exit code in RC.
run() {
	RC=0
	PATH="$TMP/bin:$PATH" YOGA_DOOR_STATE="$TMP/state" YOGA_GH="$TMP/bin/gh-here" \
		YOGA_CLAUDE_CREDS="$TMP/creds.json" bash "$TARGET" >"$TMP/out" 2>&1 || RC=$?
}

# No secret in what the script printed or in any command line it built.
no_leak() {
	local secret
	for secret in "$TOKEN" "$CLAUDE_SECRET" "$MCP_SECRET"; do
		! grep -qF -- "$secret" "$TMP/out" || fail "$1: a secret is in the output"
		! grep -qsF -- "$secret" "$TMP/ssh-args" || fail "$1: a secret is in an ssh command line"
		! grep -qsF -- "$secret" "$TMP/remote-home/gh-args" || fail "$1: a secret is in a gh command line"
	done
}

# --- the copy itself --------------------------------------------------------
setup
run
[[ $RC -eq 0 ]] || fail "copy: exit $RC: $(cat "$TMP/out")"
grep -q '^GitHub sign-in copied: the new PC is signed in as kuhyx$' "$TMP/out" || fail "copy: no GitHub line"
grep -q '^Claude sign-in copied' "$TMP/out" || fail "copy: no Claude line"
no_leak "copy"
[[ "$(cat "$TMP/remote-home/gh-token")" == "$TOKEN" ]] || fail "copy: gh on the new PC did not get the token on stdin"
grep -q '^auth login -h github.com -p https --with-token --insecure-storage$' "$TMP/remote-home/gh-args" ||
	fail "copy: gh auth login was not asked to read stdin and to keep the token in its own file"
HOSTS="$TMP/remote-home/.config/gh/hosts.yml"
[[ "$(stat -c %a "$HOSTS")" == 600 ]] || fail "copy: the GitHub file is mode $(stat -c %a "$HOSTS"), want 600"
grep -qF "oauth_token: $TOKEN" "$HOSTS" || fail "copy: the token is not in gh's own file, so a reboot loses the sign-in"
grep -q '^auth setup-git' "$TMP/remote-home/gh-args" || fail "copy: git on the new PC was not told to use the sign-in"

CREDS="$TMP/remote-home/.claude/.credentials.json"
[[ "$(stat -c %a "$CREDS")" == 600 ]] || fail "copy: the Claude file is mode $(stat -c %a "$CREDS"), want 600"
grep -qF "$CLAUDE_SECRET" "$CREDS" || fail "copy: the Claude sign-in is not in the file"
! grep -qF "$MCP_SECRET" "$CREDS" || fail "copy: the MCP sign-ins were sent too"
[[ "$(python3 -c 'import json,sys; print(sorted(json.load(open(sys.argv[1]))))' "$CREDS")" == "['claudeAiOauth']" ]] ||
	fail "copy: the file holds more than the Claude sign-in"
[[ ! -e "$CREDS.new" ]] || fail "copy: a half-written file was left behind"

# Each ssh went to the paired PC with the pinned key, and with no agent.
while IFS= read -r line; do
	[[ "$line" == *"StrictHostKeyChecking=yes"*"UserKnownHostsFile=$TMP/state/known_hosts"*"arch@192.168.1.50 "* ]] ||
		fail "copy: an ssh without the pinned host key: ${line:0:120}"
	[[ "$line" == *"IdentityAgent=none"* ]] || fail "copy: an ssh that may use the agent"
done <"$TMP/ssh-args"

# --- no paired PC: nothing is sent anywhere ---------------------------------
setup
rm "$TMP/state/paired.json"
run
[[ $RC -ne 0 ]] || fail "not paired: the script did not fail"
[[ ! -e "$TMP/ssh-args" ]] || fail "not paired: ssh ran anyway"
[[ ! -e "$TMP/remote-home/gh-token" && ! -e "$TMP/remote-home/.claude" ]] || fail "not paired: a sign-in was sent"
no_leak "not paired"

# --- the pin is gone: same ---------------------------------------------------
setup
rm "$TMP/state/known_hosts"
run
[[ $RC -ne 0 && ! -e "$TMP/ssh-args" ]] || fail "no pin: ssh ran with no pinned host key"

# --- the new PC has no gh yet: stop before any secret moves ------------------
setup
rm "$TMP/remote-bin/gh"
run
[[ $RC -ne 0 ]] || fail "no gh there: the script did not fail"
grep -q "run_all.sh base" "$TMP/out" || fail "no gh there: the message does not say what to run first"
[[ ! -e "$TMP/remote-home/.claude" ]] || fail "no gh there: the Claude sign-in was sent anyway"
no_leak "no gh there"

# --- this PC is not signed in to GitHub: stop --------------------------------
setup
GH_HERE_STATUS=1 run
[[ $RC -ne 0 ]] || fail "not signed in here: the script did not fail"
grep -q "not signed in to GitHub" "$TMP/out" || fail "not signed in here: wrong message"
[[ ! -e "$TMP/remote-home/gh-token" && ! -e "$TMP/remote-home/.claude" ]] || fail "not signed in here: a sign-in was sent"

# --- the copy fails half way: no secret in the error either ------------------
setup
cat >"$TMP/remote-bin/gh" <<'EOF'
#!/bin/bash
[[ "$1 $2" != "auth login" ]] || { cat >/dev/null; echo "error validating token" >&2; exit 1; }
EOF
run
[[ $RC -ne 0 ]] || fail "gh refuses: the script did not fail"
grep -q "did not land" "$TMP/out" || fail "gh refuses: wrong message"
[[ ! -e "$TMP/remote-home/.claude" ]] || fail "gh refuses: the Claude sign-in was sent anyway"
no_leak "gh refuses"

# --- gh there keeps the token in the keyring all the same: say so ------------
# Signed in now, gone after a reboot: the script must not call that copied.
setup
cat >"$TMP/remote-bin/gh" <<'EOF'
#!/bin/bash
case "$1 $2" in
"auth login") cat >"$HOME/gh-token" ;;
"auth status") [[ -s "$HOME/gh-token" ]] ;;
esac
EOF
run
[[ $RC -ne 0 ]] || fail "keyring only: the script did not fail"
grep -q "a reboot would lose it" "$TMP/out" || fail "keyring only: wrong message: $(cat "$TMP/out")"
! grep -q "GitHub sign-in copied" "$TMP/out" || fail "keyring only: the script said the sign-in was copied"
no_leak "keyring only"

echo "PASS: tests/test_yoga_signin_copy.sh"
