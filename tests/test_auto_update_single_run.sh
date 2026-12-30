#!/bin/bash
# Regression test: auto-system-update runs once at a time, and a killed run
# doesn't block the next one.
#
# On 2026-12-26 the unit's time limit killed a run; its lock file stayed, and
# the 2026-12-27 04:24 run was skipped. A skipped run also deleted the lock of
# the run it had found. The timer's Requires= ran the update at every boot.
# pacman, yay and sudo are stubs here: nothing real is updated.
set -euo pipefail

REPO_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
readonly REPO_DIR
fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }

grep -qE '^(Requires|Wants|BindsTo|Requisite)=auto-system-update\.service' \
	"$REPO_DIR/systemd/auto-system-update.timer" &&
	fail "the timer must not pull the update in at boot"
echo "PASS: the timer doesn't start the update when the timer itself starts"

tmp=$(mktemp -d)
trap 'pkill -KILL -f "$tmp/" || true; rm -rf "$tmp"' EXIT
# exec -a keeps $tmp in the name of the sleep, so the cleanup finds it.
cat >"$tmp/pacman" <<STUB
#!/bin/bash
[[ "\$1" == -Syuu ]] || exit 0 # only an update counts as a run
echo run >>"$tmp/ran"
exec -a "$tmp/pacman" sleep "\$(<"$tmp/secs")"
STUB
printf '#!/bin/bash\nexit 0\n' | tee "$tmp/yay" >"$tmp/sudo"
chmod +x "$tmp"/{pacman,yay,sudo}
sed -e "s|/usr/bin/|$tmp/|g; s|/var/log/|$tmp/|; s|/var/lock/|$tmp/|" \
	"$REPO_DIR/bin/auto-system-update.sh" >"$tmp/update.sh"
grep -q "if $tmp/pacman " "$tmp/update.sh" || fail "test setup: pacman isn't the stub"

update() { PATH="$tmp:$PATH" bash "$tmp/update.sh" 2>/dev/null; }
runs() { wc -l <"$tmp/ran"; }
# start_long: a run that stays in its pacman step.
start_long() {
	: >"$tmp/ran"
	echo 30 >"$tmp/secs"
	PATH="$tmp:$PATH" bash "$tmp/update.sh" 2>/dev/null &
	long=$!
	for _ in $(seq 50); do
		[[ $(runs) -eq 0 ]] || break
		sleep 0.1
	done
	[[ $(runs) -eq 1 ]] || fail "test setup: the first run never started"
	echo 0 >"$tmp/secs"
}

start_long
update
update
[[ $(runs) -eq 1 ]] || fail "a second run started while the first was live"
echo "PASS: overlapping runs do nothing, however many there are"

# Its pacman stub lives on, so this also proves a child can't hold the lock.
kill -KILL "$long"
wait "$long" 2>/dev/null || true
update
[[ $(runs) -eq 2 ]] || fail "a killed run blocked the next one"
echo "PASS: the run after a killed one goes ahead"
