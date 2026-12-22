#!/bin/bash
# Tests for run_all.sh: the parts that need no root and no real disk. The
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

# shellcheck source=../run_all.sh
source "$RUN_ALL"
set -e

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

# --- what gets installed per repo -------------------------------------------
DRY=1 HW_GPU=none HW_RAM_MB=7680 ROLE=extra
mkdir -p "$RUN_ALL_SRC"/{g,m,s} "$STATE/installed"
git init -q "$RUN_ALL_SRC/a"
git -C "$RUN_ALL_SRC/a" -c user.name=t -c user.email=t@t commit -q --allow-empty -m one
[[ "$(install_repo g gpu - auto)" == *"needs an NVIDIA GPU"* ]] || fail "gpu repo on a PC with no GPU"
[[ "$(install_repo a ram16 - auto)" == *"needs 16 GB"* ]] || fail "big repo on a small PC"
[[ "$(install_repo m main - 'bash install.sh')" == *"only on the main PC"* ]] || fail "main-only repo"
[[ "$(ROLE=main install_repo m main true 'bash install.sh')" == *"ok       install m"* ]] || fail "main PC"
[[ "$(install_repo s - - skip)" == *"nothing to install"* ]] || fail "skip"
[[ "$(install_repo nope - - auto)" == *"not cloned"* ]] || fail "repo that is not cloned"
[[ "$(install_repo a - - auto)" == *"missing  install a"* ]] || fail "repo not installed yet"
git -C "$RUN_ALL_SRC/a" rev-parse HEAD >"$STATE/installed/a"
[[ "$(install_repo a - - auto)" == *"ok       install a"* ]] || fail "repo installed at this commit"
git -C "$RUN_ALL_SRC/a" -c user.name=t -c user.email=t@t commit -q --allow-empty -m two
[[ "$(install_repo a - - auto)" == *"missing  install a"* ]] || fail "a new commit must install again"

# --- hardware ---------------------------------------------------------------
detect_hardware
[[ "$HW_TIER" =~ ^(small|medium|large)$ ]] || fail "tier"
((HW_JOBS >= 1 && HW_JOBS <= HW_THREADS)) || fail "build jobs"
[[ "$(default_hostname)" =~ ^[a-z0-9][a-z0-9-]*$ ]] || fail "hostname must be a plain name"

echo "OK: run_all.sh tests passed"
