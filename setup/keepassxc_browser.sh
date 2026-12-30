#!/bin/bash

# ============================================================================
# Turn on the browser integration of KeePassXC and put its extension in
# Helium and Chromium. setup/repos.conf runs it.
#
#   setup/keepassxc_browser.sh          set it up; again = the newest extension
#   setup/keepassxc_browser.sh check    passes when all of it is in place
#
# Two things stay for kuhy: KeePassXC reads the setting when it starts, and
# each browser asks once to be linked to the open database ("Connect").
#
# Measured 2026-12-28, each in a fresh profile:
#   - ungoogled Chromium ignores the ExtensionSettings policy, so a policy is
#     no way in. A file in /usr/share/chromium/extensions works, and Helium
#     reads that folder too. An extension Helium has from the store stays.
#   - The store answers these browsers "no update", so the .crx comes over curl
#     and Chromium gets a new version only from a new run of this script.
# ============================================================================

set -euo pipefail

readonly SYSROOT="${SYSROOT:-}"
readonly CRX_ID=oboonakemofpalcgghocfoadofidjkkk
readonly CRX_URL="${CRX_URL:-https://clients2.google.com/service/update2/crx?response=redirect&prodversion=150.0&acceptformat=crx2,crx3&x=id%3D$CRX_ID%26uc}"
readonly HOST=org.keepassxc.keepassxc_browser
readonly INI="${XDG_CONFIG_HOME:-$HOME/.config}/keepassxc/keepassxc.ini"
readonly CRX="/usr/share/keepassxc-browser/keepassxc-browser.crx"
readonly EXTERNAL="$SYSROOT/usr/share/chromium/extensions/$CRX_ID.json"
readonly CHROMIUM_HOST="$SYSROOT/etc/chromium/native-messaging-hosts/$HOST.json"

as_root() { if [[ -n $SYSROOT ]]; then "$@"; else sudo "$@"; fi; }

ini_on() { [[ -f $INI ]] && awk '/^\[/ { b = ($0 == "[Browser]") } b && $0 == "Enabled=true" { ok = 1 } END { exit !ok }' "$INI"; }

# The file has the settings of kuhy in it: only this one line changes.
turn_on() {
	local new
	ini_on && return 0
	mkdir -p "$(dirname "$INI")"
	[[ -f $INI ]] || (umask 077 && : >"$INI")
	new="$(awk '
		/^\[/ { b = ($0 == "[Browser]") }
		b && /^Enabled=/ { next }
		{ print }
		$0 == "[Browser]" { print "Enabled=true"; seen = 1 }
		END { if (!seen) print "\n[Browser]\nEnabled=true" }' "$INI")"
	printf '%s\n' "$new" >"$INI"
}

# What lets the extension start keepassxc-proxy.
host_file() {
	jq -n --arg name "$HOST" --arg origin "chrome-extension://$CRX_ID/" '{name: $name,
		description: "KeePassXC integration with native messaging support",
		path: "/usr/bin/keepassxc-proxy", type: "stdio", allowed_origins: [$origin]}'
}

check() {
	local bad=0
	ini_on || { echo "missing: browser integration in $INI" && bad=1; }
	[[ -s $SYSROOT$CRX && -s $EXTERNAL && -s $CHROMIUM_HOST ]] ||
		{ echo "missing: the extension for Chromium and Helium" && bad=1; }
	return "$bad"
}

if [[ ! -x $SYSROOT/usr/bin/keepassxc-proxy ]]; then
	echo "no KeePassXC on this PC: nothing to do"
	exit 0
fi
case "${1:-}" in
check)
	check
	exit
	;;
"") ;;
*) echo "usage: $0 [check]" >&2 && exit 2 ;;
esac

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

turn_on

# A page that is no .crx fails here, before any file is in place.
curl -fsSL --retry 3 --max-time 120 -o "$tmp/ext.crx" "$CRX_URL"
version="$(bsdtar -xOf "$tmp/ext.crx" manifest.json | jq -er .version)"
jq -n --arg crx "$CRX" --arg version "$version" \
	'{external_crx: $crx, external_version: $version}' >"$tmp/external.json"
host_file >"$tmp/chromium.json"
as_root install -Dm644 "$tmp/ext.crx" "$SYSROOT$CRX"
as_root install -Dm644 "$tmp/chromium.json" "$CHROMIUM_HOST"
as_root install -Dm644 "$tmp/external.json" "$EXTERNAL"

check
echo "KeePassXC-Browser $version is in place. Now, once:"
echo "  1. Press Ctrl+Q in KeePassXC, then super+p, and open the database."
echo "  2. Start each browser again, click the KeePassXC button in it, then Connect."
echo "     KeePassXC asks for a name for that browser: any name does."
