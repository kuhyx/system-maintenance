#!/bin/bash
# Tests for run_all.sh: the parts that need no root and no real disk (the
# half about the repos is in test_run_all_repos.sh). The
# script is sourced (it then runs nothing) with HOME, the state folder and
# the repo folder in a scratch place, and lsblk/findmnt replaced by stubs.

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
RUN_ALL="$SCRIPT_DIR/../run_all.sh"

fail() {
	printf 'FAIL: %s\n' "$1" >&2
	exit 1
}

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
export HOME="$TMP_DIR/home" XDG_STATE_HOME="$TMP_DIR/state" RUN_ALL_SRC="$TMP_DIR/src"
mkdir -p "$HOME" "$RUN_ALL_SRC"

# --- the command line -------------------------------------------------------
[[ "$(bash "$RUN_ALL" --list)" == "disk base repos tune packages install verify" ]] || fail "--list"
bash "$RUN_ALL" nosuchstage >/dev/null && fail "an unknown stage must fail"
bash "$RUN_ALL" --nosuchflag >/dev/null && fail "an unknown option must fail"
[[ "$(bash "$RUN_ALL" --dry-run disk)" == *"not on the Arch USB stick"* ]] ||
	fail "the disk stage must do nothing off the stick"
[[ ! -e "$XDG_STATE_HOME" ]] || fail "a dry run must not make the state folder"

# shellcheck source=../run_all.sh
source "$RUN_ALL"
set -e

# --- the parts in setup/ ----------------------------------------------------
[[ "$HERE" == "$(cd "$SCRIPT_DIR/.." && pwd)" ]] || fail "HERE must be the folder of the script"
for stage in "${ALL_STAGES[@]}"; do
	declare -F "stage_$stage" >/dev/null || part "$(stage_part "$stage")"
	declare -F "stage_$stage" >/dev/null || fail "no part holds the stage $stage"
done

# --- partition names --------------------------------------------------------
[[ "$(part_of /dev/sda 2)" == /dev/sda2 ]] || fail "part_of sda"
[[ "$(part_of /dev/nvme0n1 2)" == /dev/nvme0n1p2 ]] || fail "part_of nvme"
[[ "$(part_of /dev/mmcblk0 1)" == /dev/mmcblk0p1 ]] || fail "part_of mmc"

# --- Wi-Fi from the stick ---------------------------------------------------
iwd="$TMP_DIR/iwd" nm="$TMP_DIR/nm"
mkdir -p "$iwd"
printf '[Security]\nPreSharedKey=abcd\nPassphrase=secret pass\n' >"$iwd/HomeNet.psk"
# iwd's file name for the network "My WiFi !".
printf '[Security]\nPassphrase=x\n' >"$iwd/=4d7920576946692021.psk"
printf '[Security]\nPreSharedKey=00ff\n' >"$iwd/KeyOnly.psk"
: >"$iwd/Cafe.open"
copy_wifi "$iwd" "$nm"
grep -qx 'ssid=HomeNet' "$nm/HomeNet.nmconnection" || fail "wifi ssid"
grep -qx 'psk=secret pass' "$nm/HomeNet.nmconnection" || fail "wifi passphrase"
grep -qx 'ssid=My WiFi !' "$nm/=4d7920576946692021.nmconnection" || fail "wifi hex name"
grep -qx 'psk=00ff' "$nm/KeyOnly.nmconnection" || fail "wifi key without a passphrase"
[[ "$(stat -c %a "$nm/HomeNet.nmconnection")" == 600 ]] || fail "a wifi file must be private"
[[ "$(find "$nm" -type f | wc -l)" == 3 ]] || fail "only .psk networks are copied"
copy_wifi "$TMP_DIR/no-such-dir" "$TMP_DIR/nm2"
[[ ! -e "$TMP_DIR/nm2" ]] || fail "no wifi on the stick: nothing is written"

# --- which disk may be erased -----------------------------------------------
stub="$TMP_DIR/stub"
mkdir -p "$stub"
cat >"$stub/lsblk" <<'STUB'
#!/bin/bash
case "$*" in
*PKNAME*) echo sdb ;;
*) printf '%s\n' '/dev/sda disk 0 0 sata' '/dev/sdb disk 0 0 sata' '/dev/sdc disk 0 0 usb' \
	'/dev/sde disk 1 0 sata' '/dev/nvme0n1 disk 0 0 nvme' '/dev/sr0 rom 1 0 sata' \
	'/dev/zram0 disk 0 0' '/dev/sdd disk 0 1 sata' '/dev/vda disk 0 0' ;;
esac
STUB
printf '#!/bin/bash\necho /dev/sdb1\n' >"$stub/findmnt"
chmod +x "$stub/lsblk" "$stub/findmnt"
got="$(PATH="$stub:$PATH" disk_candidates | tr '\n' ' ')"
[[ "$got" == "/dev/sda /dev/nvme0n1 /dev/vda " ]] || fail "disk_candidates gave: $got"
PATH="$stub:$PATH" RUN_ALL_WIPE_DISK=/dev/sdb pick_disk >/dev/null 2>&1 && fail "the stick must never be picked"
PATH="$stub:$PATH" RUN_ALL_WIPE_DISK=/dev/sd pick_disk >/dev/null 2>&1 && fail "half a name must not match"
[[ "$(PATH="$stub:$PATH" RUN_ALL_WIPE_DISK=/dev/sda pick_disk)" == /dev/sda ]] || fail "pick_disk"
[[ "$(RUN_ALL_PASSWORD=pw pick_password)" == pw ]] || fail "pick_password"

# --- a dry run on the stick asks for no disk and erases none ----------------
# shellcheck disable=SC2329  # stage_disk calls both
out="$(
	on_stick() { return 0; }
	pick_disk() { : >"$TMP_DIR/asked"; }
	DRY=1 PATH="$stub:$PATH"
	stage_disk
)"
[[ "$out" == *"missing  Arch on a disk of this PC; it can go on: /dev/sda /dev/nvme0n1 /dev/vda"* ]] ||
	fail "a dry run on the stick names the disks: $out"
[[ ! -e "$TMP_DIR/asked" ]] || fail "a dry run must not ask which disk to erase"
# A real run goes past that line. Not as root: there it would go on to the disks.
if ((EUID != 0)); then
	# shellcheck disable=SC2329,SC2034  # stage_disk calls it and reads DRY
	out="$(
		on_stick() { return 0; }
		DRY=0
		stage_disk
	)"
	[[ "$out" == *"FAILED   disk: run this as root on the stick"* ]] || fail "a real run on the stick is not a dry run: $out"
fi

# --- packages held at one version -------------------------------------------
as_root() { "$@"; }
PACMAN_CONF="$TMP_DIR/pacman.conf"
printf '[options]\n#IgnorePkg   =\nHoldPkg = pacman glibc\n' >"$PACMAN_CONF"
pin_held godot && fail "nothing is held yet"
pin_hold godot
[[ "$(grep -c '^IgnorePkg = godot$' "$PACMAN_CONF")" == 1 ]] || fail "the first held package"
[[ "$(sed -n 2p "$PACMAN_CONF")" == "IgnorePkg = godot" ]] || fail "IgnorePkg belongs under [options]"
pin_hold xorg-server
grep -qx 'IgnorePkg = godot xorg-server' "$PACMAN_CONF" || fail "the second held package"
pin_held godot || fail "godot is held"
pin_held xorg-server || fail "the last name on the line is held"
pin_held xorg && fail "half a name is not held"
# pin_ok and pin_set, in setup/run_all_stages.sh, call it.
# shellcheck disable=SC2329
pacman() { echo "godot 4.7.2-1"; }
pin_ok godot 4.7.2-1 || fail "held at the wanted version"
pin_ok godot 4.8-1 && fail "held at another version"
pin_set godot 4.7.2-1 || fail "nothing to do must pass"
grep -qx 'IgnorePkg = godot xorg-server' "$PACMAN_CONF" || fail "a held package is not named twice"
unset -f pacman

# --- pacman is ready before the packages stage installs ---------------------
part run_all_pacman
PACMAN_LOCK="$TMP_DIR/db.lck"
lock_stale && fail "no lock file is no stale lock"
touch -d 2020-01-01 "$PACMAN_LOCK"
lock_stale || fail "a lock file from before this boot is stale"
touch "$PACMAN_LOCK"
lock_stale && fail "a lock file made in this boot may belong to a running pacman"
grep -q "step \"no pacman lock left from before this boot\" '! lock_stale' 'as_root rm -f -- \"\$PACMAN_LOCK\"'" \
	"$SCRIPT_DIR/../setup/run_all_stages.sh" || fail "the packages stage removes only a stale lock"
rm "$PACMAN_LOCK"
# The user that downloads. USERS stands in for the users of the PC. The folder
# is not there, as on Arch: no package makes /etc/sysusers.d.
SYSUSERS_D="$TMP_DIR/sysusers.d"
USERS=()
# shellcheck disable=SC2329  # download_user_ok and download_user_set call them
id() { [[ " ${USERS[*]} " == *" ${!#} "* ]]; }
# shellcheck disable=SC2329
systemd-sysusers() { USERS+=("$(awk '$1 == "u!" {print $2}' "$1")"); }
printf '[options]\nHoldPkg = pacman glibc\n\n[core]\nInclude = /etc/pacman.d/mirrorlist\n' >"$PACMAN_CONF"
download_user_ok && fail "a pacman.conf with no DownloadUser line"
download_user_set || fail "download_user_set"
[[ "$(sed -n 2p "$PACMAN_CONF")" == "DownloadUser = alpm" ]] || fail "DownloadUser belongs under [options]: $(<"$PACMAN_CONF")"
[[ "$(<"$SYSUSERS_D/alpm.conf")" == 'u! alpm - "Arch Linux Package Management" -' ]] || fail "the user file of the pacman package"
[[ "${USERS[*]}" == alpm ]] || fail "the user alpm must be made, got: ${USERS[*]}"
download_user_ok || fail "the line is there and the PC has the user"
USERS=()
download_user_ok && fail "the line names a user the PC lacks"
printf '[options]\n#DownloadUser = alpm\nDownloadUser = nobody-here \n' >"$PACMAN_CONF"
USERS=(alpm)
download_user_ok && fail "a line that is commented out, and one that names no user of the PC"
rm "$SYSUSERS_D/alpm.conf"
download_user_set || fail "download_user_set with the user there"
[[ "$(grep -c '^DownloadUser' "$PACMAN_CONF")" == 1 && ! -e "$SYSUSERS_D/alpm.conf" ]] ||
	fail "one DownloadUser line, and no second user alpm: $(<"$PACMAN_CONF")"
download_user_ok || fail "the line now names alpm"
unset -f id systemd-sysusers
PACMAN_LOG="$TMP_DIR/pacman.log"
PENDING=("godot 4.7.2-1 -> 4.8-1 [ignored]")
# shellcheck disable=SC2329  # upgraded_ok and upgrade_all call it
pacman() {
	echo "pacman $*" >>"$TMP_DIR/pacman.calls"
	[[ "$1" != -Qu ]] || printf '%s\n' "${PENDING[@]}"
}
upgraded_ok && fail "no pacman.log is no upgrade"
printf '[%s] [PACMAN] starting full system upgrade\n' "$(date -d '3 days ago' +%FT%T%z)" >"$PACMAN_LOG"
upgraded_ok && fail "an upgrade of 3 days ago is not of the last day"
printf '[%s] [PACMAN] starting full system upgrade\n' "$(date -d '1 hour ago' +%FT%T%z)" >>"$PACMAN_LOG"
upgraded_ok || fail "upgraded an hour ago and only a held package waits"
PENDING+=("vim 9.1-1 -> 9.2-1")
upgraded_ok && fail "a package waits for its upgrade"
# The hold of a package is set after the upgrade: pacman.conf does not name
# it yet, so pacman does not say [ignored].
PENDING=("godot 4.7.2-1 -> 4.8-1" "xorg-server 21.1-1 -> 21.2-1")
upgraded_ok && fail "xorg-server is not held and waits"
# The functions made in the ( ) below are called by the code under test.
# shellcheck disable=SC2329
(
	setup_file() { printf '# a comment\ngodot 4.7.2-1\n\nxorg-server 21.1-1\n'; }
	upgraded_ok || fail "a package of pins.conf that waits is no upgrade left to do"
	: >"$TMP_DIR/pacman.calls"
	upgrade_all && ((UPGRADE_BROKE == 0))
) || fail "upgrade_all"
[[ "$(<"$TMP_DIR/pacman.calls")" == $'pacman -Sy --needed --noconfirm archlinux-keyring\npacman -Su --noconfirm --ignore godot,xorg-server' ]] ||
	fail "the keyring first, then all but the held packages: $(<"$TMP_DIR/pacman.calls")"
# A failed upgrade: no install on top of it (new package lists, old packages).
# shellcheck disable=SC2329
(
	pacman() { [[ "$1" != -Su ]]; }
	upgrade_all && fail "a failed pacman -Su is a failed upgrade"
	((UPGRADE_BROKE == 1))
) || fail "upgrade_all must say that it broke"
unset -f pacman
# shellcheck disable=SC2329
stage_out() (
	DRY=1 UPGRADE_BROKE=1
	step() {
		echo "step $1"
		[[ "$1" != "packages upgraded"* ]] || ((!BROKE)) || UPGRADE_BROKE=1
	}
	stage_packages
)
out="$(BROKE=1 stage_out)"
[[ "$out" == *"step packages upgraded"*"skip     the held packages and the package sync"* ]] || fail "no skip after a failed upgrade: $out"
[[ "$out" != *"held at"* && "$out" != *"first package sync"* && "$out" != *"pkgsync timer"* ]] ||
	fail "after a failed upgrade the stage must install nothing: $out"
out="$(BROKE=0 stage_out)"
[[ "$out" == *"step godot held at 4.7.2-1"*"first package sync"*"step pkgsync timer"* && "$out" != *"skip  "* ]] ||
	fail "after an upgrade the stage goes on (and a failure of the last run is forgotten): $out"
[[ "$out" == *"step no pacman lock"*"step pacman downloads as a user of its own"*"step multilib"* ]] ||
	fail "the download user is set before the first download: $out"

# --- ~/.local/bin on the PATH -----------------------------------------------
PROFILE_D="$TMP_DIR/profile.d"
mkdir -p "$PROFILE_D"
local_bin_ok && fail "no PATH file is there yet"
local_bin_set || fail "local_bin_set"
local_bin_ok || fail "both PATH files must be there"
got="$(HOME=/h PATH=/usr/bin bash -c "source '$PROFILE_D/10-local-bin.sh'; source '$PROFILE_D/10-local-bin.sh'; echo \"\$PATH\"")"
[[ "$got" == /h/.local/bin:/usr/bin ]] || fail "a login shell must get ~/.local/bin one time, got: $got"
# shellcheck disable=SC2016  # the user manager expands these, not this shell
grep -qxF 'PATH=${HOME}/.local/bin:${PATH}' "$HOME/.config/environment.d/49-local-bin.conf" ||
	fail "user units must get ~/.local/bin"

# --- a sign-in starts by itself at a terminal -------------------------------
# script(1) gives the case a terminal of its own. The stand-in for gh signs in
# when told `ok`, and says when it got the terminal.
SIGNED="$TMP_DIR/signed"
cat >"$TMP_DIR/signin.sh" <<EOF
source "$RUN_ALL"
gh() { [[ ! -t 0 || ! -t 1 ]] || echo got-the-terminal; [[ "\$1" != ok ]] || touch "$SIGNED"; }
DRY="\${2:-0}"
sign_in "gh is not signed in" '[[ -e "$SIGNED" ]]' "gh \$1" "gh auth login"
echo "turns=\${#TURNS[@]} done=\$N_DONE"
EOF
# Piped into bash, as in the pasted line: only /dev/tty is the terminal then.
at_terminal() { script -qec "cat '$TMP_DIR/signin.sh' | bash -s -- $*" /dev/null </dev/null | tr -d '\r'; }
out="$(at_terminal ok)"
[[ "$out" == *"the sign-in starts now"*got-the-terminal*"done     signed in: gh"*"turns=0 done=1" ]] ||
	fail "at a terminal the sign-in must start and the run go on, got: $out"
rm "$SIGNED"
out="$(at_terminal no)"
[[ "$out" == *got-the-terminal*"you      gh is not signed in: gh auth login"*"turns=1 done=0" ]] ||
	fail "a sign-in that did not work must stay a turn of the owner, got: $out"
out="$(at_terminal ok 1)"
[[ "$out" != *"starts now"* && "$out" == *"turns=1 done=0" && ! -e "$SIGNED" ]] || fail "a dry run must start no sign-in, got: $out"
# The output goes to a file: no person reads it, though /dev/tty is there.
script -qec "bash '$TMP_DIR/signin.sh' ok >'$TMP_DIR/out.txt'" /dev/null </dev/null >/dev/null
[[ "$(<"$TMP_DIR/out.txt")" == *"turns=1 done=0" && ! -e "$SIGNED" ]] || fail "with no person at it a sign-in must not start"
touch "$SIGNED"
[[ "$(at_terminal no)" == "turns=0 done=0" ]] || fail "a PC that is signed in must be left alone"

# --- hardware---------------------------------------------------------------
detect_hardware
[[ "$HW_TIER" =~ ^(small|medium|large)$ ]] || fail "tier"
((HW_JOBS >= 1 && HW_JOBS <= HW_THREADS)) || fail "build jobs"
[[ "$(default_hostname)" =~ ^[a-z0-9][a-z0-9-]*$ ]] || fail "hostname must be a plain name"

echo "OK: run_all.sh tests passed"
