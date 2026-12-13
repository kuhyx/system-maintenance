#!/bin/bash
# Reboot on purpose without losing the session.
#
# 2026-12-07: kuhy asked that before a planned reboot (new kernel and Mesa)
# every running Claude session is told, then stopped, and that after the
# reboot everything comes back by itself. Run as root:
#
#   planned-reboot.sh now [--grace SECONDS] [--max-wait SECONDS] [--reason TEXT]
#       1. saves the open windows (session-resume snapshot, own file), with
#          which Claude sessions were busy;
#       2. writes the reboot notice: each Claude session sees it once, on
#          its next prompt or tool call (cc_continue_gate.py), and can save
#          its notes;
#       3. waits until every busy Claude session has read the notice and
#          had --grace SECONDS (default 120) since (2026-12-13: a session
#          inside one long command had not read it 60 s before the stop);
#          if one has not within --max-wait (default 1800), the reboot is
#          cancelled and the notice taken back;
#          then saves the windows again (a session busy at step 1 stays
#          busy, so it is told to go on afterwards);
#       4. turns on a one-shot autologin, marks the reboot as pending,
#          stops the Claude processes and reboots.
#   planned-reboot.sh after-boot
#       Run by session-resume-after-reboot.service at boot. If a planned
#       reboot is pending: wait for the autologin, turn the autologin off,
#       reopen the saved windows (Claude sessions resume; busy ones are told
#       to continue), clear the mark.
#
# The autologin file differs from gpu-hang-recover's, which deletes its own
# at each start.
#
# Test hooks: PR_SEAT_CMD (prints "USER SESSION"), PR_SR_CMD (runs
# session-resume as $1 with the rest as args), PR_KILL_CMD, PR_REBOOT_CMD,
# PR_STATE_DIR, PR_AUTOLOGIN_CONF, PR_HOME (home of $1), PR_LOGIN_WAIT, PR_POLL.

set -euo pipefail

readonly STATE="${PR_STATE_DIR:-/var/lib/session-resume}"
readonly PENDING="$STATE/reboot-pending"
readonly AUTOLOGIN_CONF="${PR_AUTOLOGIN_CONF:-/etc/lightdm/lightdm.conf.d/91-planned-reboot-autologin.conf}"
readonly SEAT_CMD="${PR_SEAT_CMD:-seat_login}"
readonly SR_CMD="${PR_SR_CMD:-sr_as_user}"
readonly UNWARNED_CMD="${PR_UNWARNED_CMD:-unwarned_as_user \"\$@\"}"
readonly WAIT_POLL="${PR_WAIT_POLL:-10}"
readonly KILL_CMD="${PR_KILL_CMD:-pkill -TERM -u \"\$1\" -x claude; sleep 10; pkill -KILL -u \"\$1\" -x claude; true}"
readonly REBOOT_CMD="${PR_REBOOT_CMD:-sync; systemctl reboot}"
readonly LOGIN_WAIT="${PR_LOGIN_WAIT:-1800}"
readonly POLL="${PR_POLL:-1}"
# Boot tries (3 per kernel) and their X checks can take a while.
readonly MAX_AGE=$((6 * 3600))
# --reason says why (default: new kernel and Mesa); the sessions read it.
before() { echo "PLANNED REBOOT of the PC in about $2 seconds (kuhy asked for it: $1). Finish or pause your current step now: write what a successor needs into your notes or handoff file and do not start long commands. This session will be stopped, then resumed by itself after the reboot."; }
after() { echo "The PC was rebooted on purpose (planned: $1) and this session was stopped mid-work. Continue where you left off; first check that what you had running (builds, servers, jobs) is still running."; }

say() { echo "planned-reboot: $*" >&2; }

# "USER SESSION" of the graphical login on seat0, if any.
seat_login() {
	loginctl list-sessions --no-legend 2>/dev/null |
		awk '$4 == "seat0" && $6 == "user" { print $3, $1; exit }'
}

# session-resume in the user's manager (it needs the user's X and i3).
# restore waits for i3 and opens windows for minutes: not waited for.
sr_as_user() {
	local user=$1
	shift
	if [[ $1 == restore ]]; then
		systemd-run -M "$user@" --user --quiet --collect \
			--unit=session-resume-reboot-restore /usr/local/bin/session-resume "$@"
	else
		systemd-run -M "$user@" --user --quiet --collect --wait \
			timeout 60 /usr/local/bin/session-resume "$@"
	fi
}

# Busy Claude sessions of $1 not yet told of notice $2 (or told < $3 s ago):
# prints them, fails while any is left.
unwarned_as_user() {
	runuser -u "$1" -- env HOME="$(getent passwd "$1" | cut -d: -f6)" \
		/usr/local/bin/session-resume unwarned --notice-id "$2" --grace "$3"
}

export -f seat_login sr_as_user unwarned_as_user

home_of() { echo "${PR_HOME:-$(getent passwd "$1" | cut -d: -f6)}"; }

sr() { # $1 = user, rest = session-resume args
	bash -c "$SR_CMD \"\$@\"" _ "$@" || say "session-resume $2 failed"
}

snapshot_file() { echo "$(home_of "$1")/.local/state/session-resume/reboot.json"; }

notice() { # $1 = user, $2 = id, $3 = seconds it stays good, $4 = grace, $5 = reason
	local f
	f="$(home_of "$1")/.claude/cache/reboot-notice.json"
	mkdir -p "$(dirname "$f")"
	printf '{"id": "%s", "until": %s, "text": "%s"}\n' \
		"$2" "$(($(date +%s) + $3))" "$(before "$5" "$4")" >"$f"
	chown "$1:" "$f" "$(dirname "$f")" 2>/dev/null || true
}

now() {
	local grace=120 maxwait=1800 reason="new kernel and Mesa" user snap id left waited=0
	while (($#)); do
		case $1 in
		--grace) grace=$2 ;;
		--max-wait) maxwait=$2 ;;
		--reason) reason=${2//[\"\\]/} ;;
		*) say "unknown option $1" && return 2 ;;
		esac
		shift 2
	done
	read -r user _ <<<"$(bash -c "$SEAT_CMD" || true)" || true
	if [[ -z ${user:-} ]]; then
		say "nobody is logged in on the screen; rebooting without a session to save"
	else
		snap=$(snapshot_file "$user")
		sr "$user" snapshot --out "$snap" --note "$(after "$reason")" --max-age "$MAX_AGE"
		id=$(date +%s)
		notice "$user" "$id" "$((maxwait + grace + 600))" "$grace" "$reason"
		say "told the Claude sessions; waiting until each busy one has read it and had ${grace}s"
		until left=$(bash -c "$UNWARNED_CMD" _ "$user" "$id" "$grace"); do
			if ((waited >= maxwait)); then
				rm -f "$(home_of "$user")/.claude/cache/reboot-notice.json"
				say "reboot cancelled: not every busy Claude session read the notice within ${maxwait}s: ${left//$'\n'/; }"
				return 1
			fi
			((waited % 60 == 0)) && say "waiting for: ${left//$'\n'/; }"
			sleep "$WAIT_POLL"
			waited=$((waited + WAIT_POLL))
		done
		sr "$user" snapshot --out "$snap" --note "$(after "$reason")" --max-age "$MAX_AGE" --merge-busy
		mkdir -p "$STATE" "$(dirname "$AUTOLOGIN_CONF")"
		printf '[Seat:*]\nautologin-user=%s\nautologin-user-timeout=0\n' "$user" >"$AUTOLOGIN_CONF"
		echo "$user" >"$PENDING"
		bash -c "$KILL_CMD" _ "$user" || say "stopping the Claude sessions failed"
	fi
	say "rebooting"
	bash -c "$REBOOT_CMD"
}

after_boot() {
	[[ -f $PENDING ]] || return 0
	local user login="" i
	user=$(cat "$PENDING")
	# The reboot it announced is over (2026-12-07: it outlived the boot).
	rm -f "$(home_of "$user")/.claude/cache/reboot-notice.json"
	for ((i = 0; i < LOGIN_WAIT; i++)); do
		login=$(bash -c "$SEAT_CMD" || true)
		[[ ${login%% *} == "$user" ]] && break
		login=""
		sleep "$POLL"
	done
	rm -f "$AUTOLOGIN_CONF" "$PENDING"
	if [[ -z $login ]]; then
		say "no login of $user within ${LOGIN_WAIT}s; nothing restored"
		return 1
	fi
	say "$user logged in; reopening the saved session"
	sr "$user" restore --snapshot "$(snapshot_file "$user")"
}

case "${1:-}" in
now)
	shift
	now "$@"
	;;
after-boot) after_boot ;;
*)
	echo "usage: $0 now [--grace SECONDS] [--max-wait SECONDS] [--reason TEXT] | after-boot" >&2
	exit 2
	;;
esac
