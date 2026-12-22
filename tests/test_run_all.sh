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

# --- what gets installed per repo -------------------------------------------
# install_repo, in setup/run_all_stages.sh, reads these.
# shellcheck disable=SC2034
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

# A real install: a function and a chain of commands both run, under one
# time limit, and a pass leaves the stamp.
DRY=0
[[ "$(install_repo a - - auto)" == *"done     install a"* ]] || fail "auto must run"
[[ "$(cat "$STATE/installed/a")" == "$(git -C "$RUN_ALL_SRC/a" rev-parse HEAD)" ]] || fail "stamp after a pass"
rm "$STATE/installed/a"
[[ "$(install_repo a - - 'true && touch made')" == *"done     install a"* ]] || fail "a chain of commands"
[[ -e "$RUN_ALL_SRC/a/made" ]] || fail "the chain must run in the repo"
rm "$STATE/installed/a"
[[ "$(install_repo a - - 'false && touch never')" == *"FAILED   install a"* ]] || fail "a failed installer"
[[ ! -e "$STATE/installed/a" ]] || fail "no stamp after a failure"
grep -q '^##### .* install a$' "$STATE/run.log" || fail "the log must name each step"

# What only the owner can give: listed as his turn, not as failed.
has_tty() { return 1; }
[[ "$(install_repo a tty - 'touch asked')" == *"you      a asks questions"* ]] || fail "tty with no terminal"
[[ ! -e "$RUN_ALL_SRC/a/asked" ]] || fail "an installer that asks must not run with no terminal"
[[ "$(install_repo a file:.config/home_guard/firebase_auth.json - 'touch seeded')" == \
	*"you      a waits for ~/.config/home_guard/firebase_auth.json: cd "*"tool.seed_session"* ]] || fail "file need"
[[ "$(file_hint .config/crdt-sync/firebase.json)" == *"from the main PC"* ]] || fail "hint for a config"
[[ "$(file_hint src/signal-bot/.env)" == *"register_bot.sh" ]] || fail "hint for the bot account"
mkdir -p "$HOME/.config/home_guard"
: >"$HOME/.config/home_guard/firebase_auth.json"
[[ "$(install_repo a file:.config/home_guard/firebase_auth.json - 'touch seeded')" == *"done     install a"* ]] ||
	fail "the file is there"
[[ "$(install_repo a tty - 'touch asked')" == *"ok       install a"* ]] || fail "installed: no terminal needed"
out="$(TURNS=() && turn "gh is not signed in" "gh auth login" >/dev/null && echo "${#TURNS[@]} ${TURNS[0]}")"
[[ "$out" == "1 gh is not signed in: gh auth login" ]] || fail "turn must keep the line for the summary"
# A repo that fetches from a private repo waits for the GitHub sign-in.
git init -q "$RUN_ALL_SRC/b"
git -C "$RUN_ALL_SRC/b" -c user.name=t -c user.email=t@t commit -q --allow-empty -m one
# shellcheck disable=SC2329  # install_repo calls gh
gh() { [[ "${GH_SIGNED_IN:-0}" == 1 ]]; }
[[ "$(install_repo b gh '[[ -e fetched ]]' 'touch fetched')" == *"you      b waits for the GitHub sign-in: gh auth login"* ]] ||
	fail "gh need, signed out"
[[ ! -e "$RUN_ALL_SRC/b/fetched" ]] || fail "no fetch from a private repo before the sign-in"
GH_SIGNED_IN=1
[[ "$(install_repo b gh '[[ -e fetched ]]' 'touch fetched')" == *"done     install b"* ]] || fail "gh need, signed in"
unset -f gh
grep -q '^macro-cam | gh |' "$SCRIPT_DIR/../setup/repos.conf" || fail "macro-cam must wait for the sign-in"
grep -q '^testsAndMisc | tty |' "$SCRIPT_DIR/../setup/repos.conf" || fail "the system setup asks: it needs a terminal"
# The page of a Flutter web app is built at setup, not by its first start.
for repo in kartka ksiegowosc; do
	grep -q "^$repo | - | .* | .*build" "$SCRIPT_DIR/../setup/repos.conf" || fail "the page of $repo must be built at setup"
done
# A check with a command substitution in it is read whole and run in the repo.
mkdir -p "$RUN_ALL_SRC/b/page"
# shellcheck disable=SC2016  # install_repo evals the check later, in the repo
[[ "$(install_repo b - '[[ -f page/out && -z "$(cd page && find src -newer out -print -quit)" ]]' 'touch page/src && touch page/out')" == \
	*"done     install b"* ]] || fail "a build that is missing must be made"
# shellcheck disable=SC2016
[[ "$(install_repo b - '[[ -f page/out && -z "$(cd page && find src -newer out -print -quit)" ]]' 'false')" == \
	*"ok       install b"* ]] || fail "a build that is newer than its code is left alone"

# --- a folder with no GitHub repo is ignored --------------------------------
# new_repo <name> [origin]: a git folder with one commit.
new_repo() {
	git init -q "$RUN_ALL_SRC/$1"
	git -C "$RUN_ALL_SRC/$1" -c user.name=t -c user.email=t@t commit -q --allow-empty -m one
	[[ -z "${2:-}" ]] || git -C "$RUN_ALL_SRC/$1" remote add origin "$2"
}
new_repo c https://github.com/kuhyx/c
new_repo d https://projects.blender.org/lab/d.git
on_github "$RUN_ALL_SRC/c" || fail "an https GitHub origin"
git -C "$RUN_ALL_SRC/c" remote set-url origin git@github.com:kuhyx/c.git
on_github "$RUN_ALL_SRC/c" || fail "an ssh GitHub origin"
on_github "$RUN_ALL_SRC/a" && fail "a folder with no origin has no GitHub repo"
on_github "$RUN_ALL_SRC/d" && fail "an origin at another host is not a GitHub repo"
# Two names that have a line in setup/repos.conf: one never pushed, one on GitHub.
new_repo book-guard
new_repo cs2-guard https://github.com/kuhyx/cs2-guard
out="$(DRY=1 stage_install)"
[[ "$out" == *"skip     book-guard (no GitHub repo)"* ]] || fail "a line in repos.conf must not install a folder with no GitHub repo"
[[ "$out" == *"missing  install cs2-guard"* ]] || fail "a GitHub repo with a line is installed"
[[ "$out" == *"missing  install c"$'\n'* ]] || fail "a GitHub repo with no line gets its dependencies"
[[ "$out" == *"skip     3 folders with no GitHub repo: a b d"* ]] || fail "folders with no GitHub repo are left alone: $out"
[[ "$out" != *"install a"* && "$out" != *"install d"* ]] || fail "a folder with no GitHub repo must not be installed"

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

# --- hardware---------------------------------------------------------------
detect_hardware
[[ "$HW_TIER" =~ ^(small|medium|large)$ ]] || fail "tier"
((HW_JOBS >= 1 && HW_JOBS <= HW_THREADS)) || fail "build jobs"
[[ "$(default_hostname)" =~ ^[a-z0-9][a-z0-9-]*$ ]] || fail "hostname must be a plain name"

echo "OK: run_all.sh tests passed"
