#!/bin/bash
# Automatic system update script for Arch Linux
# Runs pacman -Syuu and yay -Sua non-interactively
# This file is installed by setup_periodic_system.sh

set -euo pipefail

readonly LOG_FILE="/var/log/auto-system-update.log"
readonly LOCK_FILE="/var/lock/auto-system-update.lock"
readonly ACTUAL_USER="__ACTUAL_USER__"

log_msg() {
  echo "$(date '+%Y-%m-%d %H:%M:%S') - $1" | tee -a "$LOG_FILE" >&2
}

# One run at a time. The kernel drops this lock when the run ends, however it
# ends. Until 2026-12-27 the lock was the file itself: a run killed at the
# unit's time limit left it behind, and the next daily update was skipped.
# The children get 9>&-, so nothing they leave running can hold the lock.
exec 9> "$LOCK_FILE"
if ! flock -n 9; then
  log_msg "Another update is already running (lock: $LOCK_FILE). Exiting."
  exit 0
fi

# yay keeps every version it ever built or downloaded: flutter-bin alone was
# 36 GB (2026-12-30). Of each package the newest build stays, and a source
# archive goes a day after its download. The PKGBUILD clones stay.
# A running yay or makepkg may still need its files: then the next run prunes.
prune_yay_cache() {
  sudo -u "$ACTUAL_USER" -H /bin/bash -s 2>&1 9>&- << 'PRUNE' | tee -a "$LOG_FILE" > /dev/null 9>&-
set -euo pipefail
cache="${XDG_CACHE_HOME:-$HOME/.cache}/yay"
[[ -d "$cache" ]] || exit 0
if pgrep -u "$(id -u)" -x 'yay|makepkg' > /dev/null; then exit 0; fi
before=$(du -sm "$cache" 2> /dev/null | cut -f1 || true)
for dir in "$cache"/*/; do
  /usr/bin/paccache -rqk1 -c "$dir" > /dev/null || echo "paccache failed in $dir"
  [[ -e "$dir/.git" ]] || continue
  cd "$dir"
  while IFS= read -r -d '' file; do
    [[ "$file" == */* || "$file" == *.pkg.tar.* ]] ||
      find "./$file" -maxdepth 0 -type f -size +1M -ctime +0 -delete
  done < <(git ls-files -z --others)
done
echo "yay cache: $before MB -> $(du -sm "$cache" 2> /dev/null | cut -f1 || true) MB"
PRUNE
}

log_msg "=== Automatic System Update Started ==="

# --- Official repository update (pacman) ---
log_msg "Running pacman -Syuu --noconfirm ..."
if /usr/bin/pacman -Syuu --noconfirm >> "$LOG_FILE" 2>&1 9>&-; then
  log_msg "pacman update completed successfully"
else
  log_msg "pacman update failed (exit $?)"
fi

# --- AUR update (yay) ---
# yay must not run as root; run as the actual user
if command -v /usr/bin/yay > /dev/null 2>&1; then
  log_msg "Running yay -Sua --noconfirm as $ACTUAL_USER ..."
  if sudo -u "$ACTUAL_USER" /usr/bin/yay -Sua --noconfirm 2>&1 9>&- | tee -a "$LOG_FILE" > /dev/null 9>&-; then
    log_msg "yay AUR update completed successfully"
  else
    log_msg "yay AUR update failed (exit $?)"
  fi
  prune_yay_cache || log_msg "yay cache prune failed (exit $?)"
else
  log_msg "yay not found, skipping AUR updates"
fi

log_msg "=== Automatic System Update Completed ==="
