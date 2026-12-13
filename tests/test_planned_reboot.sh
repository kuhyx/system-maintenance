#!/bin/bash
# Tests for planned-reboot.sh.
#
# 2026-12-07: before a planned reboot every Claude session is told, then
# stopped; after the reboot the autologin brings the desktop back and the
# saved windows reopen (busy sessions are told to continue).

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
TARGET="$SCRIPT_DIR/../bin/planned-reboot.sh"
UNIT="$SCRIPT_DIR/../systemd/session-resume-after-reboot.service"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

fail() {
	printf 'FAIL: %s\n' "$1" >&2
	exit 1
}

W="$TMP/w"
run() { # $@ = args; SEAT = what the seat command prints
	PR_STATE_DIR="$W/state" PR_AUTOLOGIN_CONF="$W/lightdm/91.conf" PR_HOME="$W/home" \
		PR_SEAT_CMD="echo '${SEAT:-}'" PR_SR_CMD="echo sr >>$W/events; echo" \
		PR_KILL_CMD="echo kill \$1 >>$W/events" PR_REBOOT_CMD="echo reboot >>$W/events" \
		PR_UNWARNED_CMD="${UNW:-true}" PR_WAIT_POLL=1 \
		PR_LOGIN_WAIT="${WAIT:-3}" PR_POLL=0.1 \
		bash "$TARGET" "$@" >"$W/out" 2>&1
}
reset() { rm -rf "$W" && mkdir -p "$W/home" && : >"$W/events"; }

# --- now: tell, snapshot twice (the second keeps busy), autologin, stop, reboot.
reset
SEAT="kuhy 3" run now --grace 0 || fail "now must exit 0: $(cat "$W/out")"
grep -q '"text": "PLANNED REBOOT' "$W/home/.claude/cache/reboot-notice.json" ||
	fail "notice file for the Claude sessions"
[[ $(cat "$W/events") == $'sr\nsr\nkill kuhy\nreboot' ]] ||
	fail "order: snapshot, snapshot, stop Claude, reboot: $(cat "$W/events")"
grep -q 'new kernel and Mesa' "$W/home/.claude/cache/reboot-notice.json" || fail "default reason"
grep -qx 'autologin-user=kuhy' "$W/lightdm/91.conf" || fail "one-shot autologin for kuhy"
[[ $(cat "$W/state/reboot-pending") == kuhy ]] || fail "reboot-pending names the user"

# The two snapshot calls: own file, after-reboot note, long max age; the second merges busy.
PR_STATE_DIR="$W/state" PR_AUTOLOGIN_CONF="$W/lightdm/91.conf" PR_HOME="$W/home" \
	PR_SEAT_CMD="echo 'kuhy 3'" PR_SR_CMD="printf '%s|' >>$W/args" PR_KILL_CMD=true PR_UNWARNED_CMD=true \
	PR_REBOOT_CMD=true bash "$TARGET" now --grace 0 2>/dev/null
grep -q "kuhy|snapshot|--out|$W/home/.local/state/session-resume/reboot.json|--note|The PC was rebooted on purpose" "$W/args" ||
	fail "snapshot args: $(cat "$W/args")"
grep -q -- '--max-age|21600|--merge-busy|' "$W/args" || fail "second snapshot merges busy: $(cat "$W/args")"
[[ $(grep -o -- '--merge-busy' "$W/args" | wc -l) == 1 ]] || fail "only the second snapshot merges"

# --- now --reason: the sessions are told why (quotes cannot break the JSON).
reset
SEAT="kuhy 3" run now --reason 'NVIDIA "driver"' --grace 0 || fail "now --reason must exit 0: $(cat "$W/out")"
python3 -c 'import json,sys; t=json.load(open(sys.argv[1]))["text"]; assert "NVIDIA driver" in t, t' \
	"$W/home/.claude/cache/reboot-notice.json" || fail "reason in the notice"
reset
SEAT="kuhy 3" run now --bogus x && fail "unknown option must fail"
[[ ! -s $W/events ]] || fail "unknown option must not reboot"

# --- now waits until every busy session has read the notice (2026-12-13).
reset
echo 0 >"$W/n"
UNW="n=\$(cat $W/n); echo \$((n + 1)) >$W/n; echo unw \$1 \$2 \$3 >>$W/events; ((n >= 2)) || { echo 'cont-auto-x: not told yet'; false; }" \
	SEAT="kuhy 3" run now --grace 7 || fail "now must reboot once all are told: $(cat "$W/out")"
[[ $(grep -c '^unw kuhy [0-9]* 7$' "$W/events") == 3 ]] || fail "polled until ready: $(cat "$W/events")"
[[ $(tail -n 2 "$W/events") == $'kill kuhy\nreboot' ]] || fail "reboots after the wait: $(cat "$W/events")"
grep -q 'waiting for: cont-auto-x: not told yet' "$W/out" || fail "says whom it waits for"
id=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["id"])' "$W/home/.claude/cache/reboot-notice.json")
grep -q "^unw kuhy $id 7$" "$W/events" || fail "asks about the notice it wrote"

# --- a session never told within --max-wait: no reboot, notice taken back.
reset
UNW="echo 'cont-auto-y: not told yet'; false" SEAT="kuhy 3" run now --max-wait 0 &&
	fail "an untold session must cancel the reboot"
grep -q 'reboot cancelled.*cont-auto-y: not told yet' "$W/out" || fail "says why: $(cat "$W/out")"
grep -q 'kill\|reboot' "$W/events" && fail "nothing stopped or rebooted: $(cat "$W/events")"
[[ ! -e $W/home/.claude/cache/reboot-notice.json ]] || fail "notice taken back"
[[ ! -e $W/state/reboot-pending && ! -e $W/lightdm/91.conf ]] || fail "no pending mark, no autologin"

# --- the default check gets the user, the notice id and the grace (2026-12-13:
# it got none, runuser failed and the reboot could only wait and cancel).
reset
mkdir -p "$W/bin"
printf '#!/bin/bash\necho "runuser $*" >>%s\n' "$W/events" >"$W/bin/runuser"
chmod +x "$W/bin/runuser"
PATH="$W/bin:$PATH" UNW='unwarned_as_user "$@"' SEAT="kuhy 3" run now --grace 9 || fail "default check: $(cat "$W/out")"
grep -q '^runuser -u kuhy -- env HOME=.* /usr/local/bin/session-resume unwarned --notice-id [0-9]* --grace 9$' "$W/events" ||
	fail "default check passes user, id, grace: $(cat "$W/events")"

# --- now with nobody logged in: just reboot, no autologin, nothing pending.
reset
SEAT="" run now --grace 0 || fail "now without a login must exit 0"
[[ $(cat "$W/events") == reboot ]] || fail "no login: only reboot: $(cat "$W/events")"
[[ ! -e $W/lightdm/91.conf && ! -e $W/state/reboot-pending ]] || fail "no login: no autologin"

# --- after-boot, nothing pending: does nothing.
reset
run after-boot || fail "after-boot without a pending reboot must exit 0"
[[ ! -s $W/events ]] || fail "nothing pending: no restore"

# --- after-boot: the login came, autologin off, restore, mark cleared.
reset
mkdir -p "$W/state" "$W/lightdm"
echo kuhy >"$W/state/reboot-pending"
echo x >"$W/lightdm/91.conf"
mkdir -p "$W/home/.claude/cache"
echo '{"id": "1"}' >"$W/home/.claude/cache/reboot-notice.json"
SEAT="kuhy 2" run after-boot || fail "after-boot must exit 0: $(cat "$W/out")"
# 2026-12-07 22:06: the notice outlived the reboot; new sessions paused for it.
[[ ! -e $W/home/.claude/cache/reboot-notice.json ]] || fail "the reboot notice must be gone after the boot"
[[ $(cat "$W/events") == sr ]] || fail "after-boot restores once: $(cat "$W/events")"
[[ ! -e $W/lightdm/91.conf ]] || fail "autologin must be off after the login"
[[ ! -e $W/state/reboot-pending ]] || fail "pending mark must be cleared"

# --- after-boot, nobody logs in: autologin still turned off, no restore.
reset
mkdir -p "$W/state" "$W/lightdm"
echo kuhy >"$W/state/reboot-pending"
echo x >"$W/lightdm/91.conf"
SEAT="" WAIT=2 run after-boot && fail "no login must exit non-zero"
[[ ! -s $W/events && ! -e $W/lightdm/91.conf && ! -e $W/state/reboot-pending ]] ||
	fail "no login: no restore, autologin off, mark cleared"

# --- after-boot, only someone else on the seat (the greeter): no restore.
reset
mkdir -p "$W/state"
echo kuhy >"$W/state/reboot-pending"
SEAT="lightdm 1" WAIT=1 run after-boot && fail "another user's login must not count"
[[ ! -s $W/events ]] || fail "another user's login: no restore"

# Not gpu-hang-recover's file: that one is deleted at each of its starts.
grep -q '91-planned-reboot-autologin.conf' "$TARGET" || fail "own autologin file"
grep -qx 'ExecStart=/usr/local/bin/planned-reboot.sh after-boot' "$UNIT" || fail "unit exec"
grep -qx 'ConditionPathExists=/var/lib/session-resume/reboot-pending' "$UNIT" || fail "unit condition"

echo "planned-reboot: ok"
