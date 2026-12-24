#!/bin/bash
# Test for the two lines of setup/repos.conf that feed the i3 bar. The laptop
# had neither (2026-12-24), so its bar showed "20:32 ?" and "dashboard". The
# lines are read from the real file and run by the real install_repo, against
# scratch repos with a stand-in for each installer and for gh.

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPO_DIR=$(cd -- "$SCRIPT_DIR/.." && pwd)
CONF="$REPO_DIR/setup/repos.conf"

fail() {
	printf 'FAIL: %s\n' "$1" >&2
	exit 1
}

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
export HOME="$TMP_DIR/home" XDG_STATE_HOME="$TMP_DIR/state" RUN_ALL_SRC="$TMP_DIR/src"
export RAN="$TMP_DIR/ran.log"
LIMITS="$RUN_ALL_SRC/digital-wellbeing" BOARD="$RUN_ALL_SRC/issue-dashboard"
mkdir -p "$HOME" "$TMP_DIR/stub" "$LIMITS/daily-limits" "$BOARD"
: >"$RAN"

printf '#!/bin/bash\n' >"$TMP_DIR/stub/gh"
chmod +x "$TMP_DIR/stub/gh"
export PATH="$TMP_DIR/stub:$PATH"

cat >"$LIMITS/daily-limits/install.sh" <<'STUB'
echo limits >>"$RAN"
STUB
cat >"$BOARD/run.sh" <<'STUB'
echo "board $1" >>"$RAN"
STUB
for repo in "$LIMITS" "$BOARD"; do
	git init -q "$repo"
	git -C "$repo" -c user.name=t -c user.email=t@t commit -q --allow-empty -m one
done

# shellcheck source=../run_all.sh
source "$REPO_DIR/run_all.sh"
set -e
part run_all_stages
mkdir -p "$STATE/installed"
# shellcheck disable=SC2034  # install_repo reads them
HW_GPU=none HW_RAM_MB=7680 ROLE=extra DRY=0

trim() {
	local text="${1#"${1%%[![:space:]]*}"}"
	printf '%s' "${text%"${text##*[![:space:]]}"}"
}

# run_line REPO: its line, split as stage_install does it.
run_line() {
	local line needs check act
	line="$(grep "^$1 |" "$CONF")" || fail "setup/repos.conf has no line for $1"
	IFS='|' read -r _ needs check act <<<"$line"
	install_repo "$1" "${needs// /}" "$(trim "$check")" "$(trim "$act")"
}

# No role yet: the installer would publish as the main PC, so it must not run.
out="$(run_line digital-wellbeing)"
[[ "$out" == *"failover/key"* && ! -s "$RAN" ]] || fail "daily-limits ran on a PC with no role: $out"

mkdir -p "$HOME/.config/failover"
echo standby >"$HOME/.config/failover/role"
for _ in 1 2; do
	run_line digital-wellbeing >/dev/null
	run_line issue-dashboard >/dev/null
done
[[ "$(cat "$RAN")" == $'limits\nboard --no-open' ]] ||
	fail "each installer must run once, the second round none: $(cat "$RAN")"

# The failover writes the role, so its line comes first.
order="$(grep -oE '^(system-maintenance|digital-wellbeing) ' "$CONF" | tr -d ' ')"
[[ "$order" == $'system-maintenance\ndigital-wellbeing' ]] || fail "the order in repos.conf: $order"

printf 'the bar repos: all checks passed\n'
