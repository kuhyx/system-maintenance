#!/bin/bash
# auto-system-update ends the hold on linux 7.3.9 once a later stable kernel
# fixes the nouveau BAR2 change, and only then (2026-12-30).
# pacman, yay and sudo are stubs; the changelogs are local files.
set -euo pipefail

REPO_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
readonly REPO_DIR
fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin" "$tmp/logs"
cat >"$tmp/bin/pacman" <<STUB
#!/bin/bash
case "\$1" in
-Q) echo "linux \$(<"$tmp/have")" ;;
-Si) printf 'Repository      : core\nVersion         : %s\n' "\$(<"$tmp/repo")" ;;
-Syuu) cp "$tmp/pacman.conf" "$tmp/at-update" ;;
esac
STUB
printf '#!/bin/bash\nexit 0\n' | tee "$tmp/bin/yay" >"$tmp/bin/sudo"
chmod +x "$tmp"/bin/*
sed -e "s|/usr/bin/|$tmp/bin/|g; s|/var/log/|$tmp/|; s|/var/lock/|$tmp/|" \
	"$REPO_DIR/bin/auto-system-update.sh" >"$tmp/update.sh"
grep -q "if $tmp/bin/pacman -Syuu" "$tmp/update.sh" || fail "test setup: pacman isn't the stub"

readonly HELD='IgnorePkg  = godot linux linux-headers'
echo '    Fixes: 4ffab70118f8 ("x")' >"$tmp/logs/ChangeLog-7.3.11"
echo '    drm/amdgpu: other work' >"$tmp/logs/ChangeLog-7.3.12"
echo '    Fixes: 637a262b6596 ("x")' >"$tmp/logs/ChangeLog-7.3.13"
echo '    drm/amdgpu: other work' >"$tmp/logs/ChangeLog-7.3.14"
echo '    This reverts commit 637a262b6596aa8e6fee44962fcbc3cacf8b66be.' >"$tmp/logs/ChangeLog-7.4.1"

# check <installed> <in the repo> <IgnorePkg line> <line pacman -Syuu must see> <what>
check() {
	echo "$1" >"$tmp/have"
	echo "$2" >"$tmp/repo"
	printf '[options]\n%s\n#IgnorePkg   =\n' "$3" >"$tmp/pacman.conf"
	PACMAN_CONF="$tmp/pacman.conf" KERNEL_LOGS="file://$tmp/logs" PATH="$tmp/bin:$PATH" \
		bash "$tmp/update.sh" 2>/dev/null || fail "$5: the update failed"
	[[ $(sed -n 2p "$tmp/at-update") == "$4" ]] || fail "$5: $(sed -n 2p "$tmp/at-update")"
	echo "PASS: $5"
}

held=7.3.9.arch1-1
check $held 7.3.11.arch1-2 "$HELD" "$HELD" "7.3.11 itself keeps the hold"
check $held 7.3.12.arch1-1 "$HELD" "$HELD" "a release with no fix keeps the hold"
check $held 7.3.13.arch1-1 "$HELD" 'IgnorePkg  = godot' "a fix ends the hold before pacman runs"
check $held 7.3.14.arch1-1 "$HELD" 'IgnorePkg  = godot' "a fix in an earlier release counts"
check $held 7.4.arch1-1 "$HELD" "$HELD" "7.4 itself keeps the hold"
check $held 7.4.1.arch1-1 "$HELD" 'IgnorePkg  = godot' "a revert in 7.4.1 ends the hold"
check $held 7.4.2.arch1-1 "$HELD" 'IgnorePkg  = godot' "a changelog that can't be read is skipped"
check $held 7.5.3.arch1-1 "$HELD" "$HELD" "no changelog at all keeps the hold"
check 7.3.8.arch1-1 7.3.13.arch1-1 "$HELD" "$HELD" "another held version is left alone"
check $held 7.3.13.arch1-1 'IgnorePkg  = linux' 'IgnorePkg  = linux' "another IgnorePkg line is left alone"
