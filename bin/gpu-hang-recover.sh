#!/bin/bash
# Restarts the display manager when nouveau kills the display server's GPU
# channel. After such a kill the screen stays frozen while the system runs
# on (2026-12-07: RTX 3090, GSP MMU fault, hard reset needed). Restarting
# the display manager brings the login screen back; jobs outside the X
# session (builds, user services: linger is on) keep running.
#
# Another program's killed channel (a game, a browser GPU process) is only
# that program crashing, so it is ignored. At most one restart per
# GPU_HANG_MIN_INTERVAL seconds, so a fault loop cannot restart forever.
#
# Then it brings the session back: just before the restart it saves the
# seat user's open windows (session-resume snapshot), turns on a one-shot
# autologin so nobody has to type a password, waits for the new login,
# removes the autologin again and has session-resume reopen the windows
# (Terminator tabs with their Claude sessions, apps, pacman-yay-gui).
#
# Test hooks: GPU_HANG_LOG_CMD (kernel log source), GPU_HANG_RESTART_CMD,
# GPU_HANG_SEAT_CMD (prints "USER SESSION" of the seat0 login),
# GPU_HANG_SNAPSHOT_CMD / GPU_HANG_RESTORE_CMD (get USER as $1),
# GPU_HANG_AUTOLOGIN_CONF, GPU_HANG_LOGIN_WAIT (seconds).

set -euo pipefail

readonly LOG_CMD="${GPU_HANG_LOG_CMD:-journalctl -k -f -n 0 -o cat}"
readonly RESTART_CMD="${GPU_HANG_RESTART_CMD:-systemctl restart display-manager.service}"
readonly MIN_INTERVAL="${GPU_HANG_MIN_INTERVAL:-300}"
readonly KILLED_RE='nouveau [^ ]+: (Xorg|Xwayland)\[[0-9]+\]: channel [0-9]+ killed'
readonly SEAT_CMD="${GPU_HANG_SEAT_CMD:-seat_login}"
readonly RESUME=/usr/local/bin/session-resume
# Both run in the user's own manager: their environment (user bus, runtime
# dir) and outside this unit's CPU/memory caps.
readonly SNAPSHOT_CMD="${GPU_HANG_SNAPSHOT_CMD:-systemd-run -M \"\$1@\" --user --quiet --collect --wait --unit=session-resume-snapshot timeout 30 $RESUME snapshot}"
readonly RESTORE_CMD="${GPU_HANG_RESTORE_CMD:-systemd-run -M \"\$1@\" --user --quiet --collect --unit=session-resume-restore $RESUME restore}"
readonly AUTOLOGIN_CONF="${GPU_HANG_AUTOLOGIN_CONF:-/etc/lightdm/lightdm.conf.d/90-session-resume-autologin.conf}"
readonly LOGIN_WAIT="${GPU_HANG_LOGIN_WAIT:-180}"

# "USER SESSION" of the graphical login on seat0, if any.
seat_login() {
	loginctl list-sessions --no-legend 2>/dev/null |
		awk '$4 == "seat0" && $6 == "user" { print $3, $1; exit }'
}

export -f seat_login

hook() { # $1 = command string, $2 = USER
	bash -c "$1" _ "$2" || echo "gpu-hang-recover: '$1' failed" >&2
}

recover() {
	local before user after="" i
	before=$(bash -c "$SEAT_CMD" || true)
	read -r user _ <<<"$before" || true
	if [[ -n ${user:-} ]]; then
		hook "$SNAPSHOT_CMD" "$user"
		if [[ -d $(dirname "$AUTOLOGIN_CONF") ]]; then
			printf '[Seat:*]\nautologin-user=%s\nautologin-user-timeout=0\n' "$user" >"$AUTOLOGIN_CONF"
		fi
	fi
	bash -c "$RESTART_CMD" || echo "gpu-hang-recover: restart failed" >&2
	[[ -n ${user:-} ]] || return 0
	for ((i = 0; i < LOGIN_WAIT; i++)); do
		after=$(bash -c "$SEAT_CMD" || true)
		[[ -n $after && $after != "$before" ]] && break
		after=""
		sleep 1
	done
	rm -f "$AUTOLOGIN_CONF"
	if [[ -n $after ]]; then
		echo "gpu-hang-recover: new login ($after); restoring the session" >&2
		hook "$RESTORE_CMD" "${after%% *}"
	else
		echo "gpu-hang-recover: no new login within ${LOGIN_WAIT}s; nothing restored" >&2
	fi
}

# A crash mid-recovery must not leave the autologin on.
rm -f "$AUTOLOGIN_CONF"

last=-1
while IFS= read -r line; do
	[[ "$line" =~ $KILLED_RE ]] || continue
	now=$SECONDS
	if ((last >= 0 && now - last < MIN_INTERVAL)); then
		echo "gpu-hang-recover: display channel killed again within ${MIN_INTERVAL}s; not restarting" >&2
		continue
	fi
	last=$now
	echo "gpu-hang-recover: $line -> restarting the display manager" >&2
	recover
done < <($LOG_CMD)
