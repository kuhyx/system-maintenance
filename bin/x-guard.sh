#!/bin/bash
# Keeps the X display working across Mesa upgrades (kuhy runs mesa-git).
#
# Xorg draws through glamor on zink -> NVK, so a broken Mesa snapshot means
# no X at all. x-guard.service runs this each time the display manager
# starts (boot, a gpu-hang-recover restart):
#
#   check      Wait for this X start to finish. If X works, save the Mesa
#              stack as the last good one (and keep its package files).
#              If X fails after a Mesa change: put back the kept files of
#              the last good stack (if they still load), else the repo
#              Mesa, and restart the display manager. If X still fails, or
#              Mesa did not change, open Claude on tty9 with a report and
#              switch to it.
#   mark-good  Save the stack as good now, without the X check.
#
# Each X start that works also touches $RUN/x-ok: x-boot-check.sh waits
# for it before the boot counts as good (boot counting, 2026-12-07).
#
# Test hooks: XG_STATE_DIR XG_RUN_DIR XG_XLOG XG_PACMAN XG_CACHE_DIRS XG_DM_START
# (seconds since boot) XG_LDD XG_BTIME XG_WAIT XG_POLL XG_DM_FAILED_CMD
# XG_RESTART_CMD XG_CLAUDE_CMD XG_USER XG_VT.

set -euo pipefail

readonly STATE="${XG_STATE_DIR:-/var/lib/x-guard}"
readonly RUN="${XG_RUN_DIR:-/run/x-guard}"
readonly XLOG="${XG_XLOG:-/var/log/Xorg.0.log}"
# /usr/bin/pacman is the digital-wellbeing wrapper; a root repair skips it.
readonly PACMAN="${XG_PACMAN:-/usr/bin/pacman.orig}"
readonly CACHE_DIRS="${XG_CACHE_DIRS:-/var/cache/pacman/pkg /home/*/.cache/yay/*}"
readonly LDD="${XG_LDD:-ldd}"
readonly WAIT="${XG_WAIT:-120}"
readonly POLL="${XG_POLL:-2}"
readonly DM_FAILED_CMD="${XG_DM_FAILED_CMD:-systemctl is-failed --quiet display-manager.service}"
# Blocking is safe: this unit is already active, so the display manager's
# start (which Wants= x-guard) does not wait on it. After it returns the
# new start time is set, so the old X log no longer counts as fresh.
readonly RESTART_CMD="${XG_RESTART_CMD:-systemctl restart display-manager.service}"
readonly CLAUDE_CMD="${XG_CLAUDE_CMD:-claude_on_vt}"
readonly USER_NAME="${XG_USER:-$(id -nu 1000 2>/dev/null || echo root)}"
readonly VT="${XG_VT:-9}"
readonly REPO_SET=(mesa vulkan-nouveau lib32-mesa lib32-vulkan-nouveau)
# implicit-layers too: vulkan-nouveau needs it and mesa-git replaces it, so
# a rollback without its file would miss a dependency.
readonly STACK_RE='^(lib32-)?(mesa|mesa-git|vulkan-nouveau|vulkan-nouveau-git|vulkan-mesa-layers|vulkan-mesa-implicit-layers)$'
readonly OK_RE='glamor X acceleration enabled'
readonly BAD_RE='Fatal server error|glamor initiali[sz]ation failed|Failed to initiali[sz]e glamor'

say() { echo "x-guard: $*" >&2; }

# "name version" of each installed Mesa stack package.
stack() { "$PACMAN" -Q | awk -v re="$STACK_RE" '$1 ~ re { print $1, $2 }'; }

# Seconds since boot at which the display manager last started.
dm_start() {
	if [[ -n ${XG_DM_START:-} ]]; then
		echo "$XG_DM_START"
		return
	fi
	local us
	us=$(systemctl show display-manager.service -p ExecMainStartTimestampMonotonic --value)
	echo $((${us:-0} / 1000000))
}

btime() { echo "${XG_BTIME:-$(awk '/^btime/ { print $2 }' /proc/stat)}"; }

# Wall-clock time (epoch) at which the display manager last started.
dm_start_wall() {
	if [[ -n ${XG_DM_START:-} ]]; then
		echo $(($(btime) + XG_DM_START))
		return
	fi
	local at
	at=$(systemctl show --timestamp=unix display-manager.service -p ExecMainStartTimestamp --value)
	at=${at#@}
	echo "${at:-0}"
}

# The X log belongs to this display-manager start: written this boot, and
# its first stamp is not before the start. The stamp is seconds since boot
# ("[    12.100]") up to xorg-server 21 and local time ("[2026-12-23
# 12:56:48]") from 26 on. Read as seconds, the year 2026 looked like an old
# log: on 2026-12-23 a working X counted as failed and Mesa was rolled back.
fresh_log() {
	[[ -f $XLOG ]] || return 1
	(($(stat -c %Y "$XLOG") >= $(btime))) || return 1
	local first
	first=$(grep -m1 -oE '^\[( *[0-9]+\.[0-9]+|[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9:]{8})\]' "$XLOG") || return 1
	first=${first//[\[\]]/}
	if [[ $first == *-* ]]; then
		first=$(date -d "$first" +%s) || return 1
		((first >= $(dm_start_wall) - 1))
	else
		first=${first// /}
		((${first%%.*} >= $(dm_start) - 1))
	fi
}

# Prints good or bad once this X start has an outcome (bad after WAIT s).
x_state() {
	local end=$((SECONDS + WAIT))
	while ((SECONDS < end)); do
		if bash -c "$DM_FAILED_CMD"; then
			echo bad
			return
		fi
		if fresh_log; then
			grep -qE "$BAD_RE" "$XLOG" && echo bad && return
			grep -qE "$OK_RE" "$XLOG" && echo good && return
		fi
		sleep "$POLL"
	done
	echo bad
}

# Path of the package file for NAME VERSION in the caches, if any.
find_pkg() {
	local d f
	for d in $CACHE_DIRS; do
		for f in "$d/$1-$2-"*.pkg.tar.*; do
			[[ -f $f && $f != *.sig ]] && echo "$f" && return 0
		done
	done
	return 1
}

mark_good() {
	local cur name ver f files=()
	cur=$(stack)
	[[ -n $cur ]] || return 0
	mkdir -p "$STATE/good"
	if [[ -f $STATE/good.list && $cur == "$(cat "$STATE/good.list")" ]]; then
		return 0
	fi
	while read -r name ver; do
		if f=$(find_pkg "$name" "$ver"); then
			files+=("$f")
		else
			say "no package file for $name $ver; a fix falls back to the repo Mesa"
		fi
	done <<<"$cur"
	rm -f "$STATE/good/"*
	((${#files[@]} == 0)) || cp -- "${files[@]}" "$STATE/good/"
	printf '%s\n' "$cur" >"$STATE/good.list"
	say "saved the Mesa stack as good: $(tr '\n' ' ' <<<"$cur")"
}

# A crash during an upgrade leaves the lock; only pacman itself may hold it.
clear_stale_lock() {
	local lock=/var/lib/pacman/db.lck
	[[ -z ${XG_PACMAN:-} && -f $lock ]] && ! pgrep -x pacman >/dev/null &&
		rm -f "$lock" && say "removed a stale pacman lock"
	return 0
}

# The kept package files still load with the libraries of today. Checked
# before the install: on 2026-12-23 the kept NVK needed libdisplay-info.so.3,
# an upgrade had left only .so.4, and the rollback itself took the GPU away.
kept_loads() { # $@ = package files
	local dir f missing="" ok=0
	dir=$(mktemp -d)
	for f in "$@"; do
		bsdtar -xf "$f" -C "$dir" 2>/dev/null || {
			say "cannot unpack $f"
			ok=1
		}
	done
	while IFS= read -r -d '' f; do
		missing+=$(LD_LIBRARY_PATH="$dir/usr/lib:$dir/usr/lib32" "$LDD" "$f" 2>/dev/null |
			awk -v so="${f##*/}" '/not found/ { print so " needs " $1 }' || true)$'\n'
	done < <(find "$dir" -type f -name '*.so*' -print0)
	rm -rf "$dir"
	missing=$(grep . <<<"$missing" | sort -u || true)
	[[ -z $missing ]] || {
		say "the last good Mesa no longer loads: ${missing//$'\n'/, }"
		ok=1
	}
	return "$ok"
}

# Puts back the last good Mesa. Fails when Mesa is not the suspect.
fix_mesa() {
	[[ -f $STATE/good.list ]] || {
		say "no known good Mesa yet; not guessing"
		return 1
	}
	[[ $(stack) != "$(cat "$STATE/good.list")" ]] || {
		say "Mesa is the same as when X last worked; not the cause"
		return 1
	}
	clear_stale_lock
	local kept
	kept=$(find "$STATE/good" -maxdepth 1 -name '*.pkg.tar.*' 2>/dev/null | sort)
	# --ask 4: yes to "remove the conflicting mesa-git".
	local -a files=()
	[[ -z $kept ]] || mapfile -t files <<<"$kept"
	if ((${#files[@]} > 0 && ${#files[@]} == $(grep -c . "$STATE/good.list"))) && kept_loads "${files[@]}"; then
		say "X fails after a Mesa change; putting back the last good Mesa"
		"$PACMAN" -U --noconfirm --ask 4 "${files[@]}" >&2
	else
		say "X fails after a Mesa change; installing the repo Mesa"
		"$PACMAN" -S --noconfirm --ask 4 "${REPO_SET[@]}" >&2
	fi
}

write_report() {
	local r="$STATE/report.txt"
	mkdir -p "$STATE"
	{
		echo "x-guard report, $(date '+%F %T')"
		echo "X did not start (or glamor failed) after the display manager started."
		echo "x-guard tried: $1"
		echo
		echo "== Installed Mesa stack"
		stack
		echo
		echo "== Last stack with a working X ($STATE/good.list)"
		cat "$STATE/good.list" 2>/dev/null || echo "(none known)"
		echo
		echo "== $XLOG: errors"
		grep -E '\(EE\)|Fatal|glamor' "$XLOG" 2>/dev/null | tail -40 || true
		echo
		echo "== journalctl -b -u display-manager (tail)"
		journalctl -b -u display-manager.service -n 60 --no-pager 2>/dev/null || true
		echo
		echo "== /var/log/pacman.log (tail)"
		tail -40 /var/log/pacman.log 2>/dev/null || true
	} >"$r" 2>&1
	chmod 0644 "$r"
}

# Claude on its own VT (no getty there: logind spawns those on tty1-6).
claude_on_vt() {
	local prompt="$STATE/prompt.txt" help="$STATE/help.txt"
	cat >"$prompt" <<EOF
The X display on this PC does not work. x-guard (system-maintenance,
/usr/local/bin/x-guard.sh) found it at boot or at a display-manager restart.
Read the report in $STATE/report.txt first: it has what x-guard tried, the
Mesa packages, the X errors and the logs. Find the cause and fix it so that
X starts with GPU drawing (glamor) again. sudo works without a password;
the real pacman is /usr/bin/pacman.orig. Then run
'sudo systemctl restart display-manager' and tell me to press Ctrl+Alt+F7.
EOF
	cat >"$help" <<'EOF'

x-guard: the X display failed and Claude could not fix it here.
By hand: sudo /usr/bin/pacman.orig -S mesa vulkan-nouveau lib32-mesa lib32-vulkan-nouveau
then:    sudo systemctl restart display-manager   (and press Ctrl+Alt+F7)
EOF
	chmod 0644 "$prompt" "$help"
	systemctl stop x-guard-claude.service 2>/dev/null || true
	# shellcheck disable=SC2016 # $1/$2 belong to the zsh -c program.
	systemd-run --unit=x-guard-claude --collect --quiet \
		-p User="$USER_NAME" -p PAMName=login -p WorkingDirectory="~" \
		-p TTYPath="/dev/tty$VT" -p TTYReset=yes -p TTYVHangup=yes \
		-p StandardInput=tty -p StandardOutput=tty -p StandardError=tty \
		-E TERM=linux \
		/bin/zsh -i -c 'claude "$(<$1)"; cat "$2"; exec zsh -i' zsh "$prompt" "$help"
	chvt "$VT"
}

# X works on this boot: save the stack, tell x-boot-check.
x_works() {
	mark_good
	mkdir -p "$RUN"
	touch "$RUN/x-ok"
}

check() {
	local tried="no package change (no known good Mesa, or Mesa is the same as when X last worked)"
	if [[ $(x_state) == good ]]; then
		x_works
		return 0
	fi
	say "X failed"
	if fix_mesa; then
		tried="put back the last good Mesa, restarted the display manager"
		bash -c "$RESTART_CMD"
		sleep "$POLL"
		if [[ $(x_state) == good ]]; then
			say "X works again after the Mesa fix"
			x_works
			return 0
		fi
		say "X still fails after the Mesa fix"
	elif [[ -f $STATE/good.list && $(stack) != "$(cat "$STATE/good.list")" ]]; then
		tried="pacman failed while putting back the last good Mesa"
	fi
	write_report "$tried"
	say "opening Claude on tty$VT to fix X (report: $STATE/report.txt)"
	bash -c "$CLAUDE_CMD" || say "could not open Claude"
	return 1
}

export -f claude_on_vt
export STATE USER_NAME VT

case "${1:-}" in
check) check ;;
mark-good) mark_good ;;
*)
	echo "usage: $0 check|mark-good" >&2
	exit 2
	;;
esac
