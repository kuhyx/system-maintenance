#!/bin/bash
# periodic-system-maintenance puts the evening shutdown check back when the
# repo has another one. Only the installer did, so a pulled fix did nothing
# (EliteBook, 2026-12-23). The real script, with its paths in a scratch folder.
set -euo pipefail

REPO_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail() { printf 'FAIL: %s\n' "$1" >&2; cat "$tmp/out" "$tmp/log/"* >&2 2>/dev/null || true; exit 1; }

dw="$tmp/src/digital-wellbeing"
src="$dw/lib/payloads/day-specific-shutdown-check.sh"
live="$tmp/bin/day-specific-shutdown-check.sh"
mkdir -p "$dw/pacman" "$dw/lib/payloads" "$tmp/bin" "$tmp/log" "$tmp/stub"
for f in a b c; do echo true >"$dw/pacman/$f.sh"; done
for c in logger notify-send loginctl; do printf '#!/bin/bash\n' >"$tmp/stub/$c"; done
chmod +x "$tmp"/stub/*
commit() { git -C "$dw" add -A && git -C "$dw" -c user.name=t -c user.email=t@t commit -q -m x; }
git init -q "$dw"
echo 'echo new' >"$src"
commit

sed -e "s|__PACMAN_WRAPPER_INSTALL__|$dw/pacman/a.sh|" -e "s|__MAKEPKG_WRAPPER_INSTALL__|$dw/pacman/b.sh|" \
	-e "s|__HOSTS_INSTALL_SCRIPT__|$dw/pacman/c.sh|" -e "s|/var/log/|$tmp/log/|" \
	-e "s|/var/lib/|$tmp/log/lib-|" -e "s|/usr/local/bin/|$tmp/bin/|" \
	"$REPO_DIR/bin/periodic-system-maintenance.sh" >"$tmp/psm.sh"
run() { PATH="$tmp/stub:$PATH" PSM_LOCK_FILE="$tmp/lock" bash "$tmp/psm.sh" >"$tmp/out" 2>&1; }

run || fail "a PC without the check must pass"
[[ ! -e "$live" ]] || fail "a PC without the check must not get it here"
echo 'echo old' >"$live"
run || fail "a run that renews the check must pass"
[[ "$(cat "$live")" == 'echo new' && -x "$live" ]] || fail "the old check must be replaced, and be runnable"
grep -q 'Shutdown check renewed' "$tmp/log/periodic-system-maintenance.log" || fail "the log must say so"
inode=$(stat -c %i "$live")
run && [[ "$(stat -c %i "$live")" == "$inode" ]] || fail "the same check must stay as it is"

echo 'echo half-done' >"$src"
run || fail "an edit that is not committed is no failure"
[[ "$(cat "$live")" == 'echo new' ]] || fail "an edit that is not committed must not run as root"

echo 'if then' >"$src"
commit
! run || fail "a broken check must be reported"
[[ "$(cat "$live")" == 'echo new' && ! -e "$live.new" ]] || fail "a broken check must not go live"
grep -q 'Shutdown check: no usable copy' "$tmp/out" || fail "the report must name it"
echo "OK: maintenance renews the shutdown check"
