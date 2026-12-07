#!/bin/bash
# A boot counts as good only once X works.
#
# 2026-12-07: kuhy boots linux-mainline with 3 boot tries, then linux with
# 3 tries, then linux-lts (systemd-boot boot counting). A boot that gets
# up but never shows a screen would still be marked good, and its entry
# would keep being booted. x-boot-check.service sits before
# boot-complete.target and runs this: it waits for x-guard to touch
# $RUN/x-ok (X started and drew through Mesa). If that does not happen in
# time it fails, and the unit's FailureAction=reboot starts the next try.
# The unit only runs on a boot that has tries left, so it cannot loop.
#
# Test hooks: XBC_RUN_DIR, XBC_TIMEOUT (seconds), XBC_POLL (seconds).

set -euo pipefail

readonly RUN="${XBC_RUN_DIR:-/run/x-guard}"
# x-guard needs up to ~4 min when it has to put back the last good Mesa.
readonly TIMEOUT="${XBC_TIMEOUT:-480}"
readonly POLL="${XBC_POLL:-5}"

end=$((SECONDS + TIMEOUT))
while ((SECONDS < end)); do
	if [[ -f $RUN/x-ok ]]; then
		echo "x-boot-check: X works; this boot counts as good"
		exit 0
	fi
	sleep "$POLL"
done
echo "x-boot-check: X did not work within ${TIMEOUT}s; rebooting into the next boot try" >&2
exit 1
