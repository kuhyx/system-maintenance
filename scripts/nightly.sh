#!/bin/bash
# The full checks, run each night on this PC (no GitHub Actions). Every check
# runs even when an earlier one is red; the exit status names the red ones.
#
# Several of the programs under test shut the PC down or change the system, and
# `sudo` asks for no password here. So every test runs in a sandbox: read-only
# system, private /tmp and /run, no network, no other processes, no real HOME.
# tests/vmbox_boot_dns_race.sh is left out: it needs a throwaway vmbox guest.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
root="$PWD"
failed=()

# exit 75 means the build queue is busy: ask again until the command has run.
check() {
	local name="$1" rc
	shift
	echo "== $name"
	while :; do
		rc=0
		"$@" || rc=$?
		((rc == 75)) || break
	done
	((rc == 0)) || failed+=("$name")
}

command -v bwrap >/dev/null || {
	echo "RED: bwrap is missing (no test may run outside the sandbox)" >&2
	exit 1
}

[[ -x .venv/bin/python ]] || uv venv -q .venv
uv pip install -q --python .venv/bin/python -r requirements.txt

sealed=(bwrap --ro-bind / / --dev /dev --proc /proc --tmpfs /tmp --tmpfs /run
	--bind "$root" "$root" --unshare-net --unshare-pid --unshare-ipc
	--die-with-parent --setenv HOME /tmp --setenv TMPDIR /tmp
	--setenv PATH "$root/.venv/bin:/usr/local/bin:/usr/bin")

check "ty" "${sealed[@]}" ty check
check "pytest" "${sealed[@]}" python -m pytest tests -q -p no:cacheprovider
for t in tests/test_*.sh; do
	check "$t" "${sealed[@]}" timeout 600 bash "$t"
done

if ((${#failed[@]})); then
	printf 'RED: %s\n' "${failed[*]}" >&2
	exit 1
fi
echo "all checks green"
