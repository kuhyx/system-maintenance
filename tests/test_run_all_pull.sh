#!/bin/bash
# Tests for the repos stage of run_all.sh on a repo that is on the PC already
# (setup/run_all_pull.sh: pull_repos). Real git, on repos in a scratch folder;
# no network.

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)

fail() {
	printf 'FAIL: %s\n' "$1" >&2
	exit 1
}

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
export HOME="$TMP_DIR/home" XDG_STATE_HOME="$TMP_DIR/state" RUN_ALL_SRC="$TMP_DIR/src"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
mkdir -p "$HOME" "$RUN_ALL_SRC"

# shellcheck source=../run_all.sh
source "$SCRIPT_DIR/../run_all.sh"
set -e
mkdir -p "$STATE"

# The repo on GitHub: one commit when the PC cloned it, a second one since.
origin="$TMP_DIR/origin"
git init -q -b main "$origin"
printf 'one\n' >"$origin/a.txt"
printf 'one\n' >"$origin/b.txt"
git -C "$origin" add -A
git -C "$origin" commit -q -m one
first="$(git -C "$origin" rev-parse HEAD)"
for name in behind same own ahead dirty dirty-other loose gone; do
	git clone -q "$origin" "$RUN_ALL_SRC/$name"
done
printf 'two\n' >"$origin/a.txt"
git -C "$origin" commit -q -am two
second="$(git -C "$origin" rev-parse HEAD)"
head_of() { git -C "$RUN_ALL_SRC/$1" rev-parse HEAD; }

git -C "$RUN_ALL_SRC/same" pull -q
printf 'mine\n' >"$RUN_ALL_SRC/own/c.txt"
git -C "$RUN_ALL_SRC/own" add -A
git -C "$RUN_ALL_SRC/own" commit -q -m mine
own="$(head_of own)"
git -C "$RUN_ALL_SRC/ahead" pull -q
printf 'mine\n' >"$RUN_ALL_SRC/ahead/c.txt"
git -C "$RUN_ALL_SRC/ahead" add -A
git -C "$RUN_ALL_SRC/ahead" commit -q -m mine
ahead="$(head_of ahead)"
printf 'my change\n' >"$RUN_ALL_SRC/dirty/a.txt"
printf 'my change\n' >"$RUN_ALL_SRC/dirty-other/b.txt"
git -C "$RUN_ALL_SRC/loose" checkout -q --detach
git -C "$RUN_ALL_SRC/gone" remote set-url origin "$TMP_DIR/no-such-origin"

# timeout stands in for itself: it writes down what it was asked, and waits
# for a second one to start, so a run of one repo at a time shows.
mkdir "$TMP_DIR/bin" "$TMP_DIR/seen"
cat >"$TMP_DIR/bin/timeout" <<EOF
#!/bin/bash
echo "prompt=\${GIT_TERMINAL_PROMPT:-unset} \$*" >>"$TMP_DIR/asked"
if [[ -n "\${PEER_WAIT:-}" ]]; then
	touch "$TMP_DIR/seen/\$\$"
	for _ in \$(seq 100); do
		((\$(ls "$TMP_DIR/seen" | wc -l) > 1)) && break
		sleep 0.1
	done
	((\$(ls "$TMP_DIR/seen" | wc -l) > 1)) || echo alone >>"$TMP_DIR/asked"
fi
shift
exec "\$@"
EOF
chmod +x "$TMP_DIR/bin/timeout"
PATH="$TMP_DIR/bin:$PATH"

part run_all_pull
N_DONE=0
out="$(
	export PEER_WAIT=1
	pull_repos "$RUN_ALL_SRC"/{behind,same,own,ahead,dirty,dirty-other,loose,gone}
	echo "done=$N_DONE"
)"
[[ "$(head_of behind)" == "$second" ]] || fail "a repo that is behind moves forward"
[[ "$out" == *"  done     repo behind up to date (${first:0:7} -> ${second:0:7})"* ]] || fail "the line for it: $out"
[[ "$(head_of same)" == "$second" && "$out" != *"repo same"* ]] || fail "a repo that has it all: no line"
[[ "$(head_of own)" == "$own" ]] || fail "a repo with a commit of its own and news on GitHub stays"
[[ "$(head_of ahead)" == "$ahead" ]] || fail "a repo with a commit of its own and no news stays"
[[ "$(head_of dirty)" == "$first" && "$(<"$RUN_ALL_SRC/dirty/a.txt")" == "my change" ]] ||
	fail "a changed file that the news would replace: the repo stays, the file too"
[[ "$(head_of dirty-other)" == "$second" && "$(<"$RUN_ALL_SRC/dirty-other/b.txt")" == "my change" ]] ||
	fail "a changed file that the news leaves alone: the repo moves, the file stays"
[[ "$(head_of loose)" == "$first" && "$(head_of gone)" == "$first" ]] || fail "no branch, or no GitHub: the repo stays"
[[ "$out" == *"note     not moved forward"*": own dirty"$'\n'* ]] || fail "the note names own and dirty, not ahead: $out"
[[ "$out" == *"note     not on a branch that GitHub has, left as they are: loose"$'\n'* ]] || fail "the note for loose: $out"
[[ "$out" == *"note     GitHub gave no news for"*": gone"$'\n'* ]] || fail "the note for gone: $out"
[[ "$out" == *"done=2" ]] || fail "two repos moved: $out"
[[ "$(grep -c 'prompt=0 120 git -C .* fetch -q' "$TMP_DIR/asked")" == 8 ]] ||
	fail "each repo is asked once, for 120 s at most, with no password prompt: $(<"$TMP_DIR/asked")"
! grep -q alone "$TMP_DIR/asked" || fail "the repos are asked one at a time"
[[ ! -e "$STATE/pull.lost" ]] || fail "the list of repos with no answer is a scratch file"
grep -q 'no-such-origin' "$STATE/run.log" || fail "what git said goes to run.log"
[[ -z "$(pull_repos)" ]] || fail "no repo, nothing to do"

# --- a history that was rewritten on GitHub ---------------------------------
# moved has only what GitHub had; kept has a commit of its own, edited has a
# changed file that the new history changes too.
rewritten="$TMP_DIR/rewritten"
git clone -q "$origin" "$rewritten"
for name in moved kept edited; do git clone -q "$rewritten" "$RUN_ALL_SRC/$name"; done
printf 'mine\n' >"$RUN_ALL_SRC/kept/c.txt"
git -C "$RUN_ALL_SRC/kept" add -A
git -C "$RUN_ALL_SRC/kept" commit -q -m mine
kept="$(head_of kept)"
printf 'my change\n' >"$RUN_ALL_SRC/edited/a.txt"
printf 'my change\n' >"$RUN_ALL_SRC/moved/b.txt"
printf 'three\n' >"$rewritten/a.txt"
git -C "$rewritten" commit -q --amend -am 'two, in other words'
new="$(git -C "$rewritten" rev-parse HEAD)"
out="$(pull_repos "$RUN_ALL_SRC"/{moved,kept,edited})"
[[ "$(head_of moved)" == "$new" && "$(<"$RUN_ALL_SRC/moved/b.txt")" == "my change" ]] ||
	fail "a repo with nothing of its own follows the new history, its changed file stays: $out"
[[ "$out" == *"done     repo moved up to date, its history was rewritten (${second:0:7} -> ${new:0:7})"* ]] ||
	fail "the line for it: $out"
[[ "$(head_of kept)" == "$kept" ]] || fail "a repo with a commit of its own stays on the old history"
[[ "$(head_of edited)" == "$second" && "$(<"$RUN_ALL_SRC/edited/a.txt")" == "my change" ]] ||
	fail "a changed file that the new history replaces: the repo stays, the file too"
[[ "$out" == *"note     not moved forward"*": kept edited" ]] || fail "the note names both: $out"

# --- the stage --------------------------------------------------------------
# It hands over the repos that were here before the run, not the ones it
# cloned just now, and a dry run asks no one.
git -C "$RUN_ALL_SRC/behind" reset -q --hard "$first"
# shellcheck disable=SC2329,SC2030,SC2031
out="$(
	list_repos() { printf 'behind\nnew-one\n'; }
	clone_repo() { git clone -q "$origin" "$2"; }
	pull_repos() { echo "pulls: $*"; }
	stage_repos
)"
[[ "$out" == *"pulls: $RUN_ALL_SRC/behind" ]] || fail "the stage pulls what was here: $out"
: >"$TMP_DIR/asked"
# shellcheck disable=SC2329,SC2030,SC2031,SC2034
out="$(
	DRY=1
	list_repos() { printf 'behind\n'; }
	stage_repos
)"
[[ "$(head_of behind)" == "$first" && ! -s "$TMP_DIR/asked" ]] || fail "a dry run must not pull: $out"
# shellcheck disable=SC2329,SC2030,SC2031
out="$(
	list_repos() { printf 'behind\n'; }
	stage_repos
	echo "failed=$N_FAILED"
)"
[[ "$(head_of behind)" == "$second" && "$out" == *"done     repo behind up to date"*"failed=0" ]] ||
	fail "the stage, for real: $out"
# The file did not come (no clone has it yet and GitHub is not there).
git -C "$RUN_ALL_SRC/behind" reset -q --hard "$first"
# shellcheck disable=SC2329,SC2030,SC2031
out="$(
	unset -f pull_repos
	part() { :; }
	list_repos() { printf 'behind\n'; }
	stage_repos
	echo "failed=$N_FAILED"
)"
[[ "$out" == *"note     the repos that were here stay as they are"*"failed=0" ]] || fail "no pull file: a note, no failure: $out"

echo "OK: run_all.sh pull tests passed"
