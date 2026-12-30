#!/bin/bash
# Regression test: after yay, auto-system-update keeps one built version of
# each package and drops old source archives, but not while yay still runs.
# On 2026-12-30 the cache held 131 GB, most of it old versions.
# pacman, yay, sudo and pgrep are stubs; paccache is the real one.
set -euo pipefail
export LC_ALL=C

REPO_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
readonly REPO_DIR
fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }
command -v paccache >/dev/null || { echo "SKIP: no paccache"; exit 0; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin"
printf '#!/bin/bash\nexit 0\n' | tee "$tmp/bin/yay" >"$tmp/bin/pacman"
# shellcheck disable=SC2016 # the stub expands these, not this script
printf '#!/bin/bash\nshift 2\n[[ "$1" != -H ]] || shift\nexec "$@"\n' >"$tmp/bin/sudo"
printf '#!/bin/bash\n[[ -e "%s/busy" ]]\n' "$tmp" >"$tmp/bin/pgrep"
chmod +x "$tmp"/bin/*
sed -e "s|/usr/bin/pacman|$tmp/bin/pacman|; s|/usr/bin/yay|$tmp/bin/yay|g" \
	-e "s|/var/log/|$tmp/|; s|/var/lock/|$tmp/|" \
	"$REPO_DIR/bin/auto-system-update.sh" >"$tmp/update.sh"
grep -q "$tmp/bin/yay -Sua" "$tmp/update.sh" || fail "test setup: yay isn't the stub"
# A new file is never a day old, so the test counts any age as old.
sed 's/ -ctime +0 / /' "$tmp/update.sh" >"$tmp/update-aged.sh"

pkg="$tmp/home/.cache/yay/demo-bin"
mkdir -p "$pkg"
git -C "$pkg" init -q
echo 'pkgname=demo-bin' >"$pkg/PKGBUILD"
git -C "$pkg" add PKGBUILD
for v in 1.9 1.10 1.2; do echo x >"$pkg/demo-bin-$v-1-x86_64.pkg.tar.zst"; done
head -c 2M /dev/zero >"$pkg/demo-1.2.tar.gz"
echo note >"$pkg/small.txt"

update() { HOME="$tmp/home" XDG_CACHE_HOME='' PATH="$tmp/bin:$PATH" bash "$tmp/$1" 2>/dev/null; }
have() { (cd "$pkg" && printf '%s ' *); }

touch "$tmp/busy"
update update.sh
[[ $(have) == *1.2-1*1.9-1* ]] || fail "pruned while yay was running: $(have)"
rm "$tmp/busy"
echo "PASS: nothing is pruned while yay or makepkg runs"

update update.sh
[[ $(have) == "PKGBUILD demo-1.2.tar.gz demo-bin-1.10-1-x86_64.pkg.tar.zst small.txt " ]] ||
	fail "want the newest build and the fresh archive, got: $(have)"
echo "PASS: only the newest build stays, and a fresh download too"

update update-aged.sh
[[ $(have) == "PKGBUILD demo-bin-1.10-1-x86_64.pkg.tar.zst small.txt " ]] ||
	fail "want the old archive gone, got: $(have)"
echo "PASS: an old source archive goes, the clone stays"
