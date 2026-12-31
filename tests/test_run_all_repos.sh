#!/bin/bash
# Tests for run_all.sh, the half about the repos: which ones it lists, clones
# and installs, and what a dry run says on a PC that has none. The other half
# is in test_run_all.sh. The script is sourced (it then runs nothing) with
# HOME, the state folder and the repo folder in a scratch place.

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

# shellcheck source=../run_all.sh
source "$RUN_ALL"
set -e
# The install stage and what it calls are in setup/run_all_stages.sh.
part run_all_stages
part run_all_hints

# --- the list of repos ------------------------------------------------------
# A bare Arch has no python yet: a dry run there has no list, and no failure.
mkdir "$TMP_DIR/no-tools"
# shellcheck disable=SC2329,SC2034,SC2123  # stage_repos calls it, reads DRY and looks for python3
out="$(
	DRY=1 PATH="$TMP_DIR/no-tools"
	list_repos() { return 1; }
	stage_repos
	echo "failed=$N_FAILED"
)"
[[ "$out" == *"missing  the repos of $OWNER"*"failed=0" ]] || fail "a dry run with no python: $out"
# shellcheck disable=SC2329,SC2034
out="$(
	DRY=1
	list_repos() { return 1; }
	stage_repos
	echo "failed=$N_FAILED"
)"
[[ "$out" == *"FAILED   could not list the repos of $OWNER"*"failed=1" ]] || fail "a list that did not come: $out"

# --- a repo whose folder holds files already --------------------------------
# ~/.claude after claude has been started: git clone refuses such a folder.
mkdir -p "$STATE"
origin="$TMP_DIR/origin"
git init -q "$origin"
printf 'from the repo\n' >"$origin/settings.json"
mkdir "$origin/hooks"
printf 'hook\n' >"$origin/hooks/a.sh"
git -C "$origin" add -A
git -C "$origin" -c user.name=t -c user.email=t@t commit -q -m one
mkdir -p "$HOME/.claude/hooks"
printf 'secret\n' >"$HOME/.claude/.credentials.json"
printf 'local\n' >"$HOME/.claude/settings.json"
[[ "$(clone_repo "$origin" "$HOME/.claude")" == "kept what the repo replaced: $STATE/replaced/.claude" ]] ||
	fail "a clone into a folder with files"
[[ "$(cat "$HOME/.claude/settings.json")" == "from the repo" ]] || fail "the file of the repo wins"
[[ "$(cat "$HOME/.claude/hooks/a.sh")" == hook ]] || fail "the files of the repo are checked out"
[[ "$(cat "$HOME/.claude/.credentials.json")" == secret ]] || fail "a file the repo does not have stays"
[[ "$(cat "$STATE/replaced/.claude/settings.json")" == local ]] || fail "a replaced file is kept"
[[ -z "$(git -C "$HOME/.claude" status --porcelain --untracked-files=no)" ]] || fail "the clone is clean"
[[ -z "$(find "$STATE" -maxdepth 1 -name 'clone.*')" ]] || fail "the scratch clone is gone"
clone_repo "$origin" "$RUN_ALL_SRC/fresh" || fail "a clone into no folder"
[[ -f "$RUN_ALL_SRC/fresh/hooks/a.sh" ]] || fail "a plain clone"
mkdir "$TMP_DIR/busy"
: >"$TMP_DIR/busy/mine"
clone_repo "$TMP_DIR/no-such-origin" "$TMP_DIR/busy" 2>/dev/null && fail "a clone that fails must fail"
[[ ! -e "$TMP_DIR/busy/.git" && -e "$TMP_DIR/busy/mine" ]] || fail "a failed clone leaves the folder as it was"
# Nothing replaced: no folder for replaced files. The folder sits in another
# repo here, and that repo keeps its own changes whether the clone works or not.
mkdir -p "$origin/in/hooks"
: >"$origin/in/hooks/mine"
rm "$origin/hooks/a.sh"
clone_repo "$TMP_DIR/no-such-origin" "$origin/in" 2>/dev/null && fail "a failed clone inside a repo must fail"
[[ ! -e "$origin/hooks/a.sh" ]] || fail "a failed clone must not touch the repo around its folder"
printf 'changed\n' >"$origin/settings.json"
[[ -z "$(clone_repo "$origin" "$origin/in")" && ! -e "$STATE/replaced/in" ]] || fail "nothing replaced, nothing kept"
[[ -f "$origin/in/hooks/a.sh" && -e "$origin/in/hooks/mine" ]] || fail "a clone next to files that do not collide"
[[ "$(cat "$origin/settings.json")" == changed ]] || fail "a clone must not touch the repo around its folder"
rm -rf "$RUN_ALL_SRC/fresh"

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
# A dry run on a new PC: a repo it would clone is an install to come, when
# this PC can take it.
TO_CLONE[$RUN_ALL_SRC/soon]=1
[[ "$(install_repo soon - - 'bash install.sh')" == *"missing  install soon (once it is cloned)"* ]] ||
	fail "a repo that the dry run would clone"
[[ "$(install_repo soon gpu - auto)" == *"needs an NVIDIA GPU"* ]] || fail "a repo to clone that this PC can not take"
TO_CLONE=()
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
[[ "$(install_repo a ask:.answers - 'touch asked')" == *"you      a asks questions"* ]] || fail "ask with no answers"
touch "$HOME/.answers"
[[ "$(install_repo a ask:.answers - 'touch answered')" == *"done     install a"* ]] || fail "the answers are there: no terminal needed"
rm "$STATE/installed/a"
[[ "$(install_repo a file:.config/home_guard/firebase_auth.json - 'touch seeded')" == \
	*"you      a waits for ~/.config/home_guard/firebase_auth.json: cd "*"tool.seed_session"* ]] || fail "file need"
[[ "$(file_hint .config/crdt-sync/firebase.json)" == *"from the main PC"* ]] || fail "hint for a config"
[[ "$(file_hint src/signal-bot/.env)" == *"register_bot.sh" ]] || fail "hint for the bot account"
# A PC that has the guards and no session of the sync account: the summary
# says so (the Yoga, 2026-12-23: the run said nothing, the guards locked on
# no data). A PC with no guards, or with a session, gets no such line.
# shellcheck disable=SC2329  # stage_verify calls step
sync_line() { (TURNS=() && step() { :; } && stage_verify >/dev/null && echo "${#TURNS[@]} ${TURNS[*]}"); }
[[ "$(sync_line)" == "0 " ]] || fail "no sync library on this PC: no turn"
mkdir -p "$RUN_ALL_SRC/utils/crdt-sync"
[[ "$(sync_line)" == "1 the sync account has no session on this PC"*"tool.seed_session --client-id "*'oauth_client_secret)"' ]] ||
	fail "no session of the sync account: $(sync_line)"
mkdir -p "$HOME/.config/home_guard"
: >"$HOME/.config/home_guard/firebase_auth.json"
[[ "$(sync_line)" == "0 " ]] || fail "a session is there: no turn"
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
# An app kuhy retired is not installed again; Todo keeps the store behind his board.
for repo in macro-cam artgate-gen issue-dashboard fifteen-dollar-siege; do
	grep -q "^$repo | - | - | skip$" "$SCRIPT_DIR/../setup/repos.conf" || fail "$repo is retired: skip"
done
grep -q '^todo | .* | .*todo-mcp.service | bash mcp/install.sh' "$SCRIPT_DIR/../setup/repos.conf" || fail "todo: the note store only"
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

# --- a line in the private list ----------------------------------------------
new_repo hidden https://github.com/kuhyx/hidden
mkdir -p "$TMP_DIR/private/.claude/setup"
echo 'hidden | - | - | bash install.sh' >"$TMP_DIR/private/.claude/setup/repos.conf"
line="$(HOME="$TMP_DIR/private" setup_file repos.conf | grep -E '^hidden |^system-maintenance ' | cut -d' ' -f1 | tr '\n' ' ')"
[[ "$line" == "system-maintenance hidden " ]] || fail "~/.claude/setup/repos.conf is read after the public list: $line"
rm -rf "$RUN_ALL_SRC/hidden"

# --- a dry run on a PC with nothing on it -----------------------------------
# The repos stage has named what it would clone: two repos in ~/src, one with
# a line in setup/repos.conf, and the one that lives outside ~/src.
# shellcheck disable=SC2034  # stage_install reads TO_CLONE
out="$(
	DRY=1
	TO_CLONE[$RUN_ALL_SRC/wake-alarm]=1 TO_CLONE[$RUN_ALL_SRC/zz-new]=1 TO_CLONE[$HOME/.claude]=1
	stage_install
)"
[[ "$out" == *"missing  install wake-alarm (once it is cloned)"* ]] || fail "a repo to clone that has a line"
[[ "$out" == *"missing  install zz-new (once it is cloned)"* ]] || fail "a repo to clone that has no line"
[[ "$out" != *"install .claude"* ]] || fail "a repo outside ~/src gets no install"
# The pasted line: the script comes in on stdin, so it has no folder and
# fetches its parts and its lists (here from this checkout, by a file URL).
empty="$TMP_DIR/empty"
mkdir "$empty"
out="$(HOME="$empty/home" XDG_STATE_HOME="$empty/state" RUN_ALL_SRC="$empty/src" \
	RUN_ALL_URL="file://$(cd "$SCRIPT_DIR/.." && pwd)/run_all.sh" \
	bash -s -- --dry-run tune packages install <"$RUN_ALL")" || fail "the pasted line as a dry run failed: $out"
[[ "$out" != *FAILED* ]] || fail "a dry run on an empty PC has nothing that failed: $out"
[[ "$out" == *"held at "* ]] || fail "the dry run must fetch setup/pins.conf"
[[ "$out" == *"missing  first package sync"* ]] || fail "no repo yet: the package sync is missing"
[[ "$out" == *"skip     wake-alarm (not cloned)"* ]] || fail "the dry run must fetch setup/repos.conf"
[[ -z "$(ls -A "$empty")" ]] || fail "a dry run must leave nothing behind: $(find "$empty")"
# No list on disk and none to fetch is a failure, also in a dry run.
# shellcheck disable=SC2329  # stage_install calls it
out="$(
	DRY=1
	setup_file() { return 1; }
	stage_install
	echo "failed=$N_FAILED"
)"
[[ "$out" == *"FAILED   no setup/repos.conf"*"failed=1" ]] || fail "no repos.conf: $out"

echo "OK: run_all.sh repo tests passed"
