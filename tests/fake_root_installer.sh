#!/bin/bash
# What setup_periodic_system.sh (testsAndMisc, linux_configuration) writes as
# root, laid under $SYSROOT from the checkout $LIVE_REPO. The tests of
# scripts/deploy.sh and of the system-maintenance line in setup/repos.conf
# run this in place of the real installer, which needs root and a real PC.

set -euo pipefail

: "${LIVE_REPO:?}" "${SRC_ROOT:?}" "${SYSROOT:?}"

mkdir -p "$SYSROOT/usr/local/bin" "$SYSROOT/etc/systemd/system"
sed -e "s|__PACMAN_WRAPPER_INSTALL__|$SRC_ROOT/digital-wellbeing/pacman/install_pacman_wrapper.sh|g" \
	-e "s|__MAKEPKG_WRAPPER_INSTALL__|$SRC_ROOT/digital-wellbeing/pacman/install_makepkg_wrapper.sh|g" \
	-e "s|__HOSTS_INSTALL_SCRIPT__|$SRC_ROOT/digital-wellbeing/hosts-blocker/install.sh|g" \
	"$LIVE_REPO/bin/periodic-system-maintenance.sh" >"$SYSROOT/usr/local/bin/periodic-system-maintenance.sh"
sed "s|__HOSTS_INSTALL_SCRIPT__|$SRC_ROOT/digital-wellbeing/hosts-blocker/install.sh|g" \
	"$LIVE_REPO/bin/hosts-file-monitor.sh" >"$SYSROOT/usr/local/bin/hosts-file-monitor.sh"
sed "s|__HOSTS_INSTALL_SCRIPT__|$SRC_ROOT/digital-wellbeing/hosts-blocker/install.sh|g" \
	"$LIVE_REPO/bin/browser-preexec-wrapper.sh" >"$SYSROOT/usr/local/bin/browser-preexec-wrapper"
sed "s|__ACTUAL_USER__|$(id -un)|g" \
	"$LIVE_REPO/bin/auto-system-update.sh" >"$SYSROOT/usr/local/bin/auto-system-update.sh"
for u in periodic-system-maintenance.service periodic-system-maintenance.timer \
	periodic-system-startup.service hosts-file-monitor.service \
	auto-system-update.service auto-system-update.timer \
	reflector.service.d/retry-on-dns.conf gpu-hang-recover.service \
	x-guard.service x-boot-check.service session-resume-after-reboot.service; do
	mkdir -p "$(dirname "$SYSROOT/etc/systemd/system/$u")"
	cp "$LIVE_REPO/systemd/$u" "$SYSROOT/etc/systemd/system/$u"
done
# periodic_gpu_recover.sh: verbatim copies.
mkdir -p "$SYSROOT/usr/local/lib/session-resume" "$SYSROOT/etc/systemd/user"
cp "$LIVE_REPO/bin/gpu-hang-recover.sh" "$LIVE_REPO/bin/x-guard.sh" \
	"$LIVE_REPO/bin/boot-tries-reset.sh" "$LIVE_REPO/bin/x-boot-check.sh" \
	"$LIVE_REPO/bin/planned-reboot.sh" "$SYSROOT/usr/local/bin/"
mkdir -p "$SYSROOT/etc/systemd/system.conf.d"
cp "$LIVE_REPO/systemd/system.conf.d/90-watchdog.conf" "$SYSROOT/etc/systemd/system.conf.d/"
mkdir -p "$SYSROOT/etc/pacman.d/hooks"
cp "$LIVE_REPO/pacman-hooks/linux-mainline-boot-tries.hook" "$SYSROOT/etc/pacman.d/hooks/"
cp "$LIVE_REPO"/bin/session_resume.py "$LIVE_REPO"/bin/_session_resume_*.py \
	"$SYSROOT/usr/local/lib/session-resume/"
cp "$LIVE_REPO/systemd/session-resume-snapshot.service" \
	"$LIVE_REPO/systemd/session-resume-boot-restore.service" "$SYSROOT/etc/systemd/user/"
