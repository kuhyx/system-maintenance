#!/bin/bash
# Regression test: periodic-system-maintenance never runs twice at once.
#
# On the 2026-12-06 07:57 boot periodic-system-startup.service and
# periodic-system-maintenance.service (pulled in by the timer's
# Requires=) both started the script at 07:57:49. The two pacman-wrapper
# installs raced on the same files ("cp: ... File exists") and the startup
# unit failed. Two guards: the timer no longer pulls the service in when it
# starts, and the script holds a lock so an overlapping run waits.
set -euo pipefail

REPO_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
readonly REPO_DIR
readonly TIMER="$REPO_DIR/systemd/periodic-system-maintenance.timer"
readonly SCRIPT="$REPO_DIR/bin/periodic-system-maintenance.sh"
fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }

grep -qE '^(Requires|Wants|BindsTo|Requisite)=periodic-system-maintenance\.service' "$TIMER" &&
	fail "the timer must not pull the service in at boot (it already fires it)"
echo "PASS: the timer doesn't start the service when the timer itself starts"

tmp=$(mktemp -d)
holder=""
cleanup() {
	[[ -n $holder ]] && kill "$holder" 2>/dev/null
	rm -rf "$tmp"
}
trap cleanup EXIT
lock="$tmp/psm.lock"

# Hold the lock the way a running copy would, then start a second copy.
flock "$lock" sleep 30 &
holder=$!
for _ in $(seq 50); do
	flock -n "$lock" true 2>/dev/null || break
	sleep 0.1
done
flock -n "$lock" true 2>/dev/null && fail "test setup: holder never took the lock"

rc=0
out=$(PSM_LOCK_FILE="$lock" PSM_LOCK_WAIT=1 bash "$SCRIPT" 2>&1 >/dev/null) || rc=$?
((rc != 0)) || fail "a second run started while the first held the lock"
grep -q 'not starting a second one' <<<"$out" || fail "a blocked run must say why: $out"
grep -q 'Started' <<<"$out" && fail "a blocked run must stop before doing any work"
echo "PASS: an overlapping run waits for the lock and does nothing while it's held"

# The lock must come before the first piece of work.
lock_line=$(grep -n 'flock -w' "$SCRIPT" | head -1 | cut -d: -f1)
work_line=$(grep -nE '^(execute_with_log|log_message) "' "$SCRIPT" | head -1 | cut -d: -f1)
if [[ -z $lock_line || -z $work_line ]] || ((lock_line >= work_line)); then
	fail "flock (line ${lock_line:-none}) must come before the first work (line ${work_line:-none})"
fi
echo "PASS: the lock is taken before any maintenance step"
