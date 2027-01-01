#!/bin/bash
# Test for the system-maintenance line of setup/repos.conf: run_all.sh puts
# the root files of this repo on a PC that lacks them, and again on a PC that
# has them from an older setup (the Yoga, 2026-12-23: its root scripts named a
# checkout that was gone, and no run of run_all.sh looked at them). The line
# is read from the real file and run by the real install_repo, against a
# scratch repo folder, a scratch root and a stand-in for the root installer.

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
# scripts/deploy.sh and the stand-in installer read these three.
export SRC_ROOT="$RUN_ALL_SRC" LIVE_REPO="$RUN_ALL_SRC/system-maintenance" SYSROOT="$TMP_DIR/sysroot"
export SUDO_LOG="$TMP_DIR/sudo.log"
mkdir -p "$HOME" "$LIVE_REPO" "$TMP_DIR/stub"

# sudo: no root here, so it runs the command as it is and keeps the words.
cat >"$TMP_DIR/stub/sudo" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >>"$SUDO_LOG"
exec "$@"
EOF
# systemctl: the line's installers restart user services. The night run's sandbox
# has no user bus, and outside of it they must not touch the real ones.
printf '#!/bin/bash\n' >"$TMP_DIR/stub/systemctl"
chmod +x "$TMP_DIR/stub/sudo" "$TMP_DIR/stub/systemctl"
export PATH="$TMP_DIR/stub:$PATH"

# The repo as it is in this checkout, and the root installer where the line
# looks for it.
cp -R "$REPO_DIR"/{bin,systemd,pacman-hooks,scripts,setup} "$LIVE_REPO/"
git init -q "$LIVE_REPO"
git -C "$LIVE_REPO" -c user.name=t -c user.email=t@t commit -q --allow-empty -m one
installer="$RUN_ALL_SRC/testsAndMisc/linux_configuration/periodic_background/setup_periodic_system.sh"
mkdir -p "$(dirname "$installer")"
cp "$SCRIPT_DIR/fake_root_installer.sh" "$installer"

# shellcheck source=../run_all.sh
source "$REPO_DIR/run_all.sh"
set -e
part run_all_stages
mkdir -p "$STATE/installed"
# shellcheck disable=SC2034  # install_repo reads them
HW_GPU=none HW_RAM_MB=7680 ROLE=extra

# The line, split and trimmed as stage_install does it.
line="$(grep '^system-maintenance |' "$CONF")" || fail "setup/repos.conf has no line for system-maintenance"
IFS='|' read -r _ needs check act <<<"$line"
needs="${needs// /}"
check="${check#"${check%%[![:space:]]*}"}"; check="${check%"${check##*[![:space:]]}"}"
act="${act#"${act%%[![:space:]]*}"}"; act="${act%"${act##*[![:space:]]}"}"
# Its installer asks nothing, so a run with no terminal must not wait.
[[ "$needs" == - ]] || fail "the line must need nothing: $needs"
run_line() { install_repo system-maintenance "$needs" "$check" "$act"; }

# A PC with no root file of this repo: a dry run names it and changes nothing.
[[ "$(DRY=1 run_line)" == *"missing  install system-maintenance"* ]] || fail "a dry run on a PC with no root files"
[[ ! -e "$SYSROOT" && ! -e "$SUDO_LOG" ]] || fail "a dry run must not install"
# A real run starts the root installer, as root, and the files are there.
DRY=0
[[ "$(run_line)" == *"done     install system-maintenance"* ]] || fail "the root installer must run: $(cat "$STATE/run.log")"
grep -q 'periodic_background/setup_periodic_system.sh$' "$SUDO_LOG" || fail "the installer must run as root: $(cat "$SUDO_LOG")"
cmp -s "$LIVE_REPO/systemd/x-guard.service" "$SYSROOT/etc/systemd/system/x-guard.service" || fail "no root unit after the install"
# The next run finds them and starts nothing.
: >"$SUDO_LOG"
[[ "$(run_line)" == *"ok       install system-maintenance"* ]] || fail "equal root files must be left alone"
[[ ! -s "$SUDO_LOG" ]] || fail "the installer ran with nothing to do"

# The Yoga: the files are there, from an older setup, with the path of a
# checkout that is gone. The stamp says "installed at this commit"; the
# check must not trust it.
monitor="$SYSROOT/usr/local/bin/hosts-file-monitor.sh"
sed -i "s|$SRC_ROOT/digital-wellbeing|/home/old/testsAndMisc/linux_configuration|" "$monitor"
grep -q /home/old/ "$monitor" || fail "the test did not make the file stale"
[[ "$(DRY=1 run_line)" == *"missing  install system-maintenance"* ]] || fail "a stale root file must be seen"
[[ "$(run_line)" == *"done     install system-maintenance"* ]] || fail "a stale root file must be replaced"
! grep -q /home/old/ "$monitor" || fail "the stale path is still there"

# An installer that fails is a failure of the run, not a pass.
printf 'exit 1\n' >"$installer"
rm "$monitor"
[[ "$(run_line)" == *"FAILED   install system-maintenance"* ]] || fail "a failed root installer must fail the step"

# After the system setup (its installer is in that repo), before the shims.
order="$(grep -n -o '^\(testsAndMisc\|system-maintenance\|pacman-yay-gui\) |' "$CONF" | cut -d: -f2 | tr -d ' |\n')"
[[ "$order" == testsAndMiscsystem-maintenancepacman-yay-gui ]] || fail "the order of the last lines: $order"

echo "OK: run_all.sh root file tests passed"
