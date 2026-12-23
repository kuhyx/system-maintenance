#!/bin/bash
# Tests for bin/repos-follow.sh, the hourly step by which a PC that is not the
# main one takes what was pushed. Real git, real pull_repos and install_repo,
# on repos in a scratch folder; the installers are stand-ins.

# The stand-ins expand their own variables, and "a && b || fail" only reports.
# shellcheck disable=SC2015,SC2016
set -euo pipefail

REPO_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
export HOME="$TMP_DIR/home" XDG_STATE_HOME="$TMP_DIR/state" RUN_ALL_SRC="$TMP_DIR/src"
export RUN_ALL_OWNER=owner RAN="$TMP_DIR/ran" TOLD="$TMP_DIR/told"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
SELF="$RUN_ALL_SRC/system-maintenance"
INSTALLED="$XDG_STATE_HOME/run_all/installed"
mkdir -p "$HOME" "$RUN_ALL_SRC" "$TMP_DIR/stub" "$TMP_DIR/owner" "$INSTALLED"

fail() {
	printf 'FAIL: %s\n%s\n' "$1" "${OUT:-}" >&2
	exit 1
}

printf '#!/bin/bash\nprintf "%%s\\n" "$*" >>"$TOLD"\n' >"$TMP_DIR/stub/notify-send"
sed 's/>>"$TOLD"/>>"$TOLD.bar"/' "$TMP_DIR/stub/notify-send" >"$TMP_DIR/stub/systemd-run"
printf '#!/bin/bash\n' >"$TMP_DIR/stub/systemctl"
chmod +x "$TMP_DIR"/stub/*
export PATH="$TMP_DIR/stub:$PATH"

push() { # push <repo> <file> <text>: a commit on "GitHub"
	mkdir -p "$(dirname "$TMP_DIR/owner/$1/$2")"
	printf '%s\n' "$3" >"$TMP_DIR/owner/$1/$2"
	git -C "$TMP_DIR/owner/$1" add -A
	git -C "$TMP_DIR/owner/$1" commit -q -m "$2"
}
new_repo() { # new_repo <repo>: on GitHub and, installed, on this PC
	git init -q -b main "$TMP_DIR/owner/$1"
	push "$1" install.sh "echo $1 >>\"\$RAN\""
	push "$1" pyproject.toml 'version = "1"'
	git clone -q "$TMP_DIR/owner/$1" "$RUN_ALL_SRC/$1"
	git -C "$RUN_ALL_SRC/$1" rev-parse HEAD >"$INSTALLED/$1"
}
follow() {
	: >"$RAN"
	: >"$TOLD"
	: >"$TOLD.bar"
	OUT="$(bash "$SELF/bin/repos-follow.sh" </dev/null 2>&1)" || fail "repos-follow failed"
}
head_of() { git -C "$1" rev-parse HEAD; }
at_github() { [[ "$(head_of "$RUN_ALL_SRC/$1")" == "$(head_of "$TMP_DIR/owner/$1")" ]]; }

for name in guard asks root web plain; do new_repo "$name"; done
# This repo as it is on disk now, with a list of its own.
git init -q -b main "$TMP_DIR/owner/system-maintenance"
cp -R "$REPO_DIR/run_all.sh" "$REPO_DIR/setup" "$REPO_DIR/bin" "$TMP_DIR/owner/system-maintenance/"
push system-maintenance setup/repos.conf 'guard | - | - | bash install.sh
asks | ask:.answers | - | bash install.sh
root | - | - | echo root >>"$RAN"; false
web | - | - | auto
system-maintenance | - | [[ ! -e ~/stale ]] | echo self >>"$RAN"; rm ~/stale'
git clone -q "$TMP_DIR/owner/system-maintenance" "$SELF"

follow
[[ ! -s "$RAN" && ! -s "$TOLD" ]] || fail "nothing new: nothing to install, no message"

# Code only: the pull is all.
push guard code.py 'print(1)'
push guard pyproject.toml 'version = "2"'
follow
at_github guard || fail "the pushed code must come here"
[[ ! -s "$RAN" && ! -s "$TOLD" ]] || fail "code and a version number need no installer"

# A pinned package, a unit file or a dependency: the installer runs, once.
for news in 'requirements.txt|a==2' 'guard.service|[Unit]' 'pyproject.toml|dependencies = ["b"]'; do
	push guard "${news%%|*}" "${news#*|}"
	follow
	[[ "$(cat "$RAN")" == guard ]] || fail "${news%%|*} changed: the installer must run once"
	[[ ! -s "$TOLD" ]] || fail "an installer that passed needs no message"
	follow
	[[ ! -s "$RAN" ]] || fail "the installer ran again with no news"
done

# pkgsync pulls this repo by itself, and a PC can go off after the pull: news
# that some other pull brought counts too.
push guard requirements.txt 'a==3'
git -C "$RUN_ALL_SRC/guard" pull -q
follow
[[ "$(cat "$RAN")" == guard ]] || fail "news that came with another pull"

# An installer that needs the password fails: one message, not one an hour,
# and the others still run.
push root requirements.txt 'a==2'
push guard requirements.txt 'a==4'
follow
[[ "$(sort "$RAN")" == $'guard\nroot' ]] || fail "a failed installer must not stop the others"
grep -q 'install root' "$TOLD" || fail "the message must name the repo"
! grep -q 'install guard' "$TOLD" || fail "the message names a repo that is fine"
grep -q "run_all.sh install" "$TOLD" || fail "the message must say what to type"
follow
[[ ! -s "$TOLD" && ! -s "$RAN" ]] || fail "one message for a change, not one each hour"

# The message is seen with no notification service too: a bar, and only then.
[[ ! -s "$TOLD.bar" ]] || fail "a shown message needs no bar"
mv "$TMP_DIR/stub/notify-send" "$TMP_DIR/notify-send"
printf '#!/bin/bash\nexit 1\n' >"$TMP_DIR/stub/notify-send"
chmod +x "$TMP_DIR/stub/notify-send"
push root requirements.txt 'a==3'
follow
grep -q 'i3-nagbar .*install root.*run_all.sh install' "$TOLD.bar" || fail "no notification service: a bar must say it"
mv "$TMP_DIR/notify-send" "$TMP_DIR/stub/notify-send"

# An installer that asks waits for its owner until the answers are there.
push asks requirements.txt 'a==2'
follow
[[ ! -s "$RAN" ]] && grep -q 'asks asks questions' "$TOLD" || fail "it asks: it must wait for a terminal"
touch "$HOME/.answers"
push asks requirements.txt 'a==3'
follow
[[ "$(cat "$RAN")" == asks && ! -s "$TOLD" ]] || fail "with the answers there it must run by itself"

# A repo with only lock files, and one with no line: the pull is all.
push web requirements.txt 'a==2'
push plain requirements.txt 'a==2'
follow
at_github web && at_github plain && [[ ! -s "$RAN" && ! -s "$TOLD" ]] || fail "web and plain need the pull alone"

# This repo: any news asks its own check, which compares the root files.
push system-maintenance bin/some-root-file.sh 'true'
follow
[[ ! -s "$RAN" ]] || fail "the root files are the same: no installer"
touch "$HOME/stale"
push system-maintenance bin/some-root-file.sh 'false'
follow
[[ "$(cat "$RAN")" == self ]] || fail "a root file that differs must be put in"

# A repo with work of its own stays, and one of another owner is not touched.
printf 'mine\n' >"$RUN_ALL_SRC/guard/code.py"
push guard code.py 'print(2)'
mkdir "$TMP_DIR/other"
git clone -q --bare "$TMP_DIR/owner/plain" "$TMP_DIR/other/plain"
git -C "$RUN_ALL_SRC/plain" remote set-url origin "$TMP_DIR/other/plain"
push plain code.py 'print(2)'
follow
[[ "$(cat "$RUN_ALL_SRC/guard/code.py")" == mine ]] || fail "work of its own must stay"
! at_github plain || fail "a repo of another owner must stay"

echo "OK: repos-follow tests passed"
