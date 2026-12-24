#!/bin/bash
# Test for the utils line of setup/repos.conf: run_all.sh gives a PC the
# free-day and the sick-day pool, each with its sync timer. No stage did (the
# Yoga, 2026-12-23: no timer of the two, so it counted days off of the main
# PC as missed and showed a LeetCode debt of 24 where the main PC had 8). The
# line is read from the real file and run by the real install_repo, against
# a scratch utils folder with a stand-in for each installer and for systemctl.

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
export UNITS="$TMP_DIR/units" RAN="$TMP_DIR/ran.log"
UTILS="$RUN_ALL_SRC/utils"
mkdir -p "$HOME" "$UNITS" "$TMP_DIR/stub" "$UTILS/freedays" "$UTILS/sickdays"
: >"$RAN"

# systemctl: a unit is enabled when its file is in $UNITS. As the real one,
# 'is-enabled' with more than one name passes when one of them is enabled.
cat >"$TMP_DIR/stub/systemctl" <<'STUB'
#!/bin/bash
[[ "$1" == --user && "$2" == is-enabled ]] || { echo "systemctl stub: $*" >&2; exit 64; }
shift 2
for unit in "$@"; do
	[[ ! -e "$UNITS/$unit" ]] || exit 0
done
exit 1
STUB
chmod +x "$TMP_DIR/stub/systemctl"
export PATH="$TMP_DIR/stub:$PATH"

# Each installer says that it ran and from which folder, and enables its timer.
for pool in freedays sickdays; do
	cat >"$UTILS/$pool/install.sh" <<STUB
#!/bin/bash
printf '$pool %s\n' "\$PWD" >>"\$RAN"
: >"\$UNITS/$pool-sync.timer"
STUB
done
mkdir -p "$UTILS/gatelock/systemd"
echo '[Unit]' >"$UTILS/gatelock/systemd/evening-gates.service"
EVENING="$HOME/.config/systemd/user/evening-gates.service"
cat >"$UTILS/gatelock/install_evening_gates.sh" <<STUB
printf 'evening %s\n' "\$PWD" >>"\$RAN"
install -D gatelock/systemd/evening-gates.service "$EVENING"
STUB
mkdir -p "$UTILS/plain_docs/.venv/bin"
cat >"$UTILS/plain_docs/install.sh" <<'STUB'
printf 'plain_docs %s\n' "$PWD" >>"$RAN"
install -m 755 /dev/null plain_docs/.venv/bin/plain-docs-hook
mkdir -p plain_docs/.venv/lean_models
STUB
mkdir -p "$UTILS/gate_cap"
cat >"$UTILS/gate_cap/install.sh" <<'STUB'
printf 'gate_cap %s %s\n' "$1" "$PWD" >>"$RAN"
: >"$UNITS/gate-cap.timer"
STUB
git init -q "$UTILS"
git -C "$UTILS" -c user.name=t -c user.email=t@t commit -q --allow-empty -m one

# shellcheck source=../run_all.sh
source "$REPO_DIR/run_all.sh"
set -e
part run_all_stages
mkdir -p "$STATE/installed"
# shellcheck disable=SC2034  # install_repo reads them
HW_GPU=none HW_RAM_MB=7680 ROLE=extra

# The line, split and trimmed as stage_install does it.
line="$(grep '^utils |' "$CONF")" || fail "setup/repos.conf has no line for utils"
IFS='|' read -r _ needs check act <<<"$line"
needs="${needs// /}"
check="${check#"${check%%[![:space:]]*}"}"; check="${check%"${check##*[![:space:]]}"}"
act="${act#"${act%%[![:space:]]*}"}"; act="${act%"${act##*[![:space:]]}"}"
# The two installers ask nothing, and a PC that is not the main one needs
# the pools as well.
[[ "$needs" == - ]] || fail "the line must need nothing: $needs"
run_line() { install_repo utils "$needs" "$check" "$act"; }

# A new PC, no timer: a dry run names the repo and starts nothing.
[[ "$(DRY=1 run_line)" == *"missing  install utils"* ]] || fail "a dry run on a PC with no timer"
[[ ! -s "$RAN" ]] || fail "a dry run must not install"
# A real run starts both installers, in the utils folder, free days first
# (the sick-day installer puts freedays in its venv).
DRY=0
[[ "$(run_line)" == *"done     install utils"* ]] || fail "the installers must run: $(cat "$STATE/run.log")"
[[ "$(cat "$RAN")" == "freedays $UTILS"$'\n'"sickdays $UTILS"$'\n'"evening $UTILS"$'\n'"plain_docs $UTILS"$'\n'"gate_cap --timer $UTILS" ]] || fail "the installers, in order, in utils: $(cat "$RAN")"
# The next run finds the two timers and starts nothing.
: >"$RAN"
[[ "$(run_line)" == *"ok       install utils"* ]] || fail "a PC with both timers must be left alone"
[[ ! -s "$RAN" ]] || fail "an installer ran with nothing to do"

# The Yoga at 13:22: the free-day timer was there (put in by hand), the
# sick-day timer was not. One timer is not enough.
rm "$UNITS/sickdays-sync.timer"
[[ "$(DRY=1 run_line)" == *"missing  install utils"* ]] || fail "a PC with one timer of the two must be seen"
[[ "$(run_line)" == *"done     install utils"* ]] || fail "the missing timer must be put in"
[[ -e "$UNITS/sickdays-sync.timer" ]] || fail "the sick-day timer is still not there"
# The same with the other one gone.
rm "$UNITS/freedays-sync.timer"
[[ "$(DRY=1 run_line)" == *"missing  install utils"* ]] || fail "a PC with no free-day timer must be seen"
[[ "$(run_line)" == *"done     install utils"* ]] || fail "the free-day timer must be put in"

# The EliteBook, 2026-12-23: both timers, no unit for the evening tasks, so
# the PC shut down without offering them. A unit of an older day counts too.
rm "$EVENING"
[[ "$(run_line)" == *"done     install utils"* && -e "$EVENING" ]] || fail "the evening unit must be put in"
echo '# old' >"$EVENING"
[[ "$(DRY=1 run_line)" == *"missing  install utils"* ]] || fail "an old evening unit must be seen"
[[ "$(run_line)" == *"done     install utils"* ]] || fail "the old evening unit must be replaced"

# A PC from before 2026-12-24 has all of that, and no limit on its git hooks.
rm "$UNITS/gate-cap.timer"
[[ "$(DRY=1 run_line)" == *"missing  install utils"* ]] || fail "a PC with no gate-cap timer must be seen"
[[ "$(run_line)" == *"done     install utils"* && -e "$UNITS/gate-cap.timer" ]] || fail "the gate-cap timer must be put in"

# The docs check without its small model needs 9 s of a commit's 10 on a laptop.
rmdir "$UTILS/plain_docs/.venv/lean_models"
[[ "$(DRY=1 run_line)" == *"missing  install utils"* ]] || fail "a PC with no lean docs model must be seen"
[[ "$(run_line)" == *"done     install utils"* && -d "$UTILS/plain_docs/.venv/lean_models" ]] || fail "the lean docs model must be made"

# An installer that fails is a failure of the run, and the second one does
# not hide it.
printf 'exit 1\n' >"$UTILS/freedays/install.sh"
rm "$UNITS/freedays-sync.timer"
[[ "$(run_line)" == *"FAILED   install utils"* ]] || fail "a failed installer must fail the step"

echo "OK: run_all.sh pool installer tests passed"
