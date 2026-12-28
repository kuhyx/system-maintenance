#!/bin/bash

# ============================================================================
# Turn on the browser integration of KeePassXC and put its extension in
# Helium, Chromium and LibreWolf. setup/repos.conf runs it.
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
#   - LibreWolf takes the extension from its policy and updates it by itself.
# ============================================================================

set -euo pipefail

readonly SYSROOT="${SYSROOT:-}"
readonly CRX_ID=oboonakemofpalcgghocfoadofidjkkk
readonly XPI_ID=keepassxc-browser@keepassxc.org
readonly CRX_URL="${CRX_URL:-https://clients2.google.com/service/update2/crx?response=redirect&prodversion=150.0&acceptformat=crx2,crx3&x=id%3D$CRX_ID%26uc}"
readonly XPI_URL=https://addons.mozilla.org/firefox/downloads/latest/keepassxc-browser/latest.xpi
readonly HOST=org.keepassxc.keepassxc_browser
readonly INI="${XDG_CONFIG_HOME:-$HOME/.config}/keepassxc/keepassxc.ini"
readonly CRX="/usr/share/keepassxc-browser/keepassxc-browser.crx"
readonly EXTERNAL="$SYSROOT/usr/share/chromium/extensions/$CRX_ID.json"
readonly CHROMIUM_HOST="$SYSROOT/etc/chromium/native-messaging-hosts/$HOST.json"
readonly LIBREWOLF_HOST="$HOME/.librewolf/native-messaging-hosts/$HOST.json"
readonly LIBREWOLF_POLICY="$SYSROOT/etc/librewolf/policies/policies.json"
# LibreWolf reads this one only while the file above is not there.
readonly LIBREWOLF_DEFAULTS="$SYSROOT/usr/lib/librewolf/distribution/policies.json"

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

# host_file <key> <value>: what lets the extension start keepassxc-proxy.
host_file() {
	jq -n --arg name "$HOST" --arg key "$1" --arg value "$2" '{name: $name,
		description: "KeePassXC integration with native messaging support",
		path: "/usr/bin/keepassxc-proxy", type: "stdio", ($key): [$value]}'
}

policy_on() { jq -e --arg id "$XPI_ID" '.policies.ExtensionSettings[$id].install_url' "$LIBREWOLF_POLICY" >/dev/null 2>&1; }

has_librewolf() { [[ -d $SYSROOT/usr/lib/librewolf ]]; }

check() {
	local bad=0
	ini_on || { echo "missing: browser integration in $INI" && bad=1; }
	[[ -s $SYSROOT$CRX && -s $EXTERNAL && -s $CHROMIUM_HOST ]] ||
		{ echo "missing: the extension for Chromium and Helium" && bad=1; }
	if has_librewolf && ! { [[ -s $LIBREWOLF_HOST ]] && policy_on; }; then
		echo "missing: the extension for LibreWolf" && bad=1
	fi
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
host_file allowed_origins "chrome-extension://$CRX_ID/" >"$tmp/chromium.json"
as_root install -Dm644 "$tmp/ext.crx" "$SYSROOT$CRX"
as_root install -Dm644 "$tmp/chromium.json" "$CHROMIUM_HOST"
as_root install -Dm644 "$tmp/external.json" "$EXTERNAL"

if has_librewolf; then
	host_file allowed_extensions "$XPI_ID" >"$tmp/librewolf.json"
	install -Dm644 "$tmp/librewolf.json" "$LIBREWOLF_HOST"
	# Merged: the blockers of digital-wellbeing keep their rules in this file.
	base="$LIBREWOLF_POLICY"
	[[ -s $base ]] || base="$LIBREWOLF_DEFAULTS"
	[[ -s $base ]] || { base="$tmp/empty.json" && echo '{}' >"$base"; }
	jq --arg id "$XPI_ID" --arg url "$XPI_URL" \
		'.policies.ExtensionSettings[$id] = {installation_mode: "normal_installed", install_url: $url}' \
		"$base" >"$tmp/policies.json"
	as_root install -Dm644 "$tmp/policies.json" "$LIBREWOLF_POLICY"
fi

check
echo "KeePassXC-Browser $version is in place. Now, once:"
echo "  1. Press Ctrl+Q in KeePassXC, then super+p, and open the database."
echo "  2. Start each browser again, click the KeePassXC button in it, then Connect."
echo "     KeePassXC asks for a name for that browser: any name does."
