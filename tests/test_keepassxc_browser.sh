#!/bin/bash
# Test for setup/keepassxc_browser.sh: SYSROOT keeps the system files in a
# temp folder, and a small archive stands in for the extension of the store.

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
SETUP="$SCRIPT_DIR/../setup/keepassxc_browser.sh"

fail() {
	printf 'FAIL: %s\n' "$1" >&2
	exit 1
}

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
export HOME="$TMP_DIR/home" SYSROOT="$TMP_DIR/root" CRX_URL="file://$TMP_DIR/ext.crx"
unset XDG_CONFIG_HOME
INI="$HOME/.config/keepassxc/keepassxc.ini"
EXTERNAL="$SYSROOT/usr/share/chromium/extensions/oboonakemofpalcgghocfoadofidjkkk.json"
POLICY="$SYSROOT/etc/librewolf/policies/policies.json"
mkdir -p "$HOME/.config/keepassxc" "$SYSROOT/usr/bin"

bash "$SETUP" check >/dev/null || fail "a PC with no KeePassXC needs nothing"

printf '#!/bin/sh\n' >"$SYSROOT/usr/bin/keepassxc-proxy"
chmod +x "$SYSROOT/usr/bin/keepassxc-proxy"
mkdir -p "$SYSROOT/usr/lib/librewolf" "$(dirname "$POLICY")"
printf '[Browser]\nCustomProxyLocation=\nEnabled=false\n\n[GUI]\nEnabled=false\n' >"$INI"
chmod 600 "$INI"
echo '{"policies":{"WebsiteFilter":{"Block":["x"]},"ExtensionSettings":{"other@x":{"a":1}}}}' >"$POLICY"

if bash "$SETUP" check >/dev/null; then fail "check must see that nothing is in place"; fi

echo '<html>an error page</html>' >"$TMP_DIR/ext.crx"
if bash "$SETUP" >/dev/null 2>&1; then fail "a page that is no extension must fail"; fi
[[ ! -e $EXTERNAL ]] || fail "a bad download must leave no file behind"

echo '{"version":"1.2.3"}' >"$TMP_DIR/manifest.json"
bsdtar -cf "$TMP_DIR/ext.crx" --format zip -C "$TMP_DIR" manifest.json
bash "$SETUP" >/dev/null || fail "the set-up fails"
bash "$SETUP" check || fail "check must pass after the set-up"

[[ "$(cat "$INI")" == $'[Browser]\nEnabled=true\nCustomProxyLocation=\n\n[GUI]\nEnabled=false' ]] ||
	fail "only the switch in [Browser] may change: $(cat "$INI")"
[[ "$(stat -c %a "$INI")" == 600 ]] || fail "the settings must stay private"
[[ "$(jq -r .external_version "$EXTERNAL")" == 1.2.3 ]] || fail "Chromium needs the version of the file"
jq -e '.policies | .WebsiteFilter.Block == ["x"] and .ExtensionSettings["other@x"].a == 1
	and .ExtensionSettings["keepassxc-browser@keepassxc.org"].installation_mode == "normal_installed"' \
	"$POLICY" >/dev/null || fail "the policy must keep the rules of the blockers"

cp "$INI" "$TMP_DIR/before.ini"
bash "$SETUP" >/dev/null
cmp -s "$INI" "$TMP_DIR/before.ini" || fail "a second run must not change the settings"

rm "$INI"
bash "$SETUP" >/dev/null
grep -qx 'Enabled=true' "$INI" || fail "a new PC gets the settings file"

echo "PASS: KeePassXC-Browser gets in place and keeps the other settings"
