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
# Test hooks: GPU_HANG_LOG_CMD (kernel log source), GPU_HANG_RESTART_CMD.

set -euo pipefail

readonly LOG_CMD="${GPU_HANG_LOG_CMD:-journalctl -k -f -n 0 -o cat}"
readonly RESTART_CMD="${GPU_HANG_RESTART_CMD:-systemctl restart display-manager.service}"
readonly MIN_INTERVAL="${GPU_HANG_MIN_INTERVAL:-300}"
readonly KILLED_RE='nouveau [^ ]+: (Xorg|Xwayland)\[[0-9]+\]: channel [0-9]+ killed'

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
	bash -c "$RESTART_CMD" || echo "gpu-hang-recover: restart failed" >&2
done < <($LOG_CMD)
