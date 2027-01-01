#!/bin/bash
# Regression tests for bin/browser-preexec-wrapper.sh.
#
# The bug these guard (2026-11-20): the log-size watchdog ran `sleep 60` with
# the wrapper's stdout/stderr inherited. When the browser exited, the wrapper
# killed the watchdog subshell but not its `sleep`, which kept the caller's
# pipe open for up to 60 s. Any caller reading the wrapper's output through a
# pipe or $(...) (scripts, headless --dump-dom runs, agents) hung for a minute
# after a browser that had already exited.
#
# Runs fully sandboxed: fake sudo, a stub hosts installer and a fake browser.
# Parts 6-9 cover the short way to a Helium that already runs, part 10 app windows
# with a page of this PC.

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPO_DIR=$(cd -- "$SCRIPT_DIR/.." && pwd)
TARGET_SCRIPT="$REPO_DIR/bin/browser-preexec-wrapper.sh"
# A wrapper whose browser has exited must release the caller's pipe at once;
# the stub preexec and fake browser take a few ms, so 3 s is generous.
readonly PIPE_BUDGET_SEC=3
# Upper bound for one run; well below the 60 s watchdog sleep the bug leaked.
readonly RUN_TIMEOUT_SEC=10

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

TMP_DIR=$(mktemp -d)
cleanup() {
  # A red run leaves the leaked `sleep 60` behind; reap it by its marker cwd.
  pgrep -f "^sleep 60$" | while read -r pid; do
    [[ $(readlink "/proc/$pid/cwd" 2>/dev/null) == "$TMP_DIR"* ]] && kill "$pid" 2>/dev/null
  done || true
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

# The wrapper resolves the real browser as /usr/bin/<its own name>; when that
# is absent it takes the first argument instead. Pick a Chromium-family name
# (those get the watchdog) that is not installed here.
pick_absent_chromium_name() {
  local name
  for name in vivaldi-stable brave-browser brave thorium-browser google-chrome; do
    [[ -x /usr/bin/$name ]] || {
      echo "$name"
      return 0
    }
  done
  return 1
}

NAME=$(pick_absent_chromium_name) || fail "every Chromium-family name is installed; cannot sandbox"
BIN_DIR="$TMP_DIR/bin"
mkdir -p "$BIN_DIR" "$TMP_DIR/state"
WRAPPER="$BIN_DIR/$NAME"
HOSTS_MARKER="$TMP_DIR/hosts_ran"
STUB_HOSTS="$TMP_DIR/hosts-install.sh"

sed "s|__HOSTS_INSTALL_SCRIPT__|$STUB_HOSTS|g" "$TARGET_SCRIPT" >"$WRAPPER"
chmod +x "$WRAPPER"

# The stub records one argument per line in the marker, so test 2 can check
# each flag, and exits STUB_RC so test 5 can make the install fail.
cat >"$STUB_HOSTS" <<EOF
#!/bin/bash
printf '%s\n' "\$@" >$(printf %q "$HOSTS_MARKER")
exit "\${STUB_RC:-0}"
EOF
chmod +x "$STUB_HOSTS"

# Fake logger: the wrapper discards the installer's output, so a failed
# install must leave a journal line; this records it instead.
LOGGER_LOG="$TMP_DIR/logger.log"
cat >"$BIN_DIR/logger" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >>$(printf %q "$LOGGER_LOG")
EOF
chmod +x "$BIN_DIR/logger"

# Fake sudo: drop -n and run the command as-is.
cat >"$BIN_DIR/sudo" <<'EOF'
#!/bin/bash
[[ ${1:-} == -n ]] && shift
exec "$@"
EOF
chmod +x "$BIN_DIR/sudo"

# Fake browser: refuses to "start" unless the hosts preexec already ran, then
# prints a DOM and exits with FAKE_RC.
FAKE_BROWSER="$TMP_DIR/fake-browser"
cat >"$FAKE_BROWSER" <<EOF
#!/bin/bash
[[ -f $HOSTS_MARKER ]] || exit 99
echo '<html></html>'
exit "\${FAKE_RC:-0}"
EOF
chmod +x "$FAKE_BROWSER"

run_env=(env "PATH=$BIN_DIR:$PATH" "XDG_STATE_HOME=$TMP_DIR/state")

# 1. Output read through a pipe: EOF must arrive within the budget.
rm -f "$HOSTS_MARKER"
start=$EPOCHREALTIME
set +e
(cd "$TMP_DIR" && timeout "$RUN_TIMEOUT_SEC" bash -c '"$@" | cat >/dev/null' _ \
  "${run_env[@]}" "$WRAPPER" "$FAKE_BROWSER" --headless=new --dump-dom about:blank)
pipe_rc=$?
set -e
elapsed=$(awk -v s="$start" -v e="$EPOCHREALTIME" 'BEGIN { printf "%.2f", e - s }')
echo "piped run: rc=$pipe_rc elapsed=${elapsed}s (budget ${PIPE_BUDGET_SEC}s)"
[[ $pipe_rc -ne 124 ]] || fail "caller's pipe still open after ${RUN_TIMEOUT_SEC}s: watchdog leaked it"
awk -v e="$elapsed" -v b="$PIPE_BUDGET_SEC" 'BEGIN { exit !(e <= b) }' ||
  fail "piped run took ${elapsed}s, budget ${PIPE_BUDGET_SEC}s"
[[ $pipe_rc -eq 0 ]] || fail "piped run exited $pipe_rc, expected 0 (99 = browser started before hosts preexec)"

# 2. The hosts preexec still runs before every launch.
[[ -f $HOSTS_MARKER ]] || fail "hosts install script was not run before the browser"
# A browser launch must not queue behind another install.sh run (up to 300 s
# on its lock): it passes --skip-if-busy, which waits ~5 s and exits 0.
grep -qx -- '--skip-if-busy' "$HOSTS_MARKER" ||
  fail "hosts install ran with args '$(cat "$HOSTS_MARKER")', expected --skip-if-busy"
# Nor wait on the network: --cached-only builds /etc/hosts from the cached
# list (a stalled download held the launch up to ~2 min); the timer downloads.
grep -qx -- '--cached-only' "$HOSTS_MARKER" ||
  fail "hosts install ran with args '$(tr '\n' ' ' <"$HOSTS_MARKER")', expected --cached-only"

# 3. The browser's exit code still propagates.
set +e
(cd "$TMP_DIR" && FAKE_RC=3 timeout "$RUN_TIMEOUT_SEC" "${run_env[@]}" "$WRAPPER" "$FAKE_BROWSER" >/dev/null 2>&1)
rc=$?
set -e
[[ $rc -eq 3 ]] || fail "wrapper exited $rc, expected the browser's 3"

# 4. The per-launch log still records the exit verdict.
log=$(find "$TMP_DIR/state/browser-crash-logs" -name "$NAME-*.log" -newer "$HOSTS_MARKER" | head -1)
[[ -n $log ]] || fail "no per-launch log written"
grep -q '^exit code: 3$' "$log" || fail "log $log lacks the exit verdict"

# 5. A failed install (e.g. --cached-only with no cache) still starts the
# browser -- the blocks stay enforced by chattr +i and the file guard -- but
# leaves a journal line instead of failing silently.
rm -f "$HOSTS_MARKER" "$LOGGER_LOG"
set +e
(cd "$TMP_DIR" && STUB_RC=1 timeout "$RUN_TIMEOUT_SEC" "${run_env[@]}" "$WRAPPER" "$FAKE_BROWSER" >/dev/null 2>&1)
rc=$?
set -e
[[ $rc -eq 0 ]] || fail "wrapper exited $rc after a failed hosts install, expected the browser's 0"
grep -qs 'hosts install exited 1' "$LOGGER_LOG" ||
  fail "a failed hosts install left no journal line (logger got: '$(cat "$LOGGER_LOG" 2>/dev/null)')"

# 6. helium-browser with a Helium that runs: the wrapper asks it for a window
# over its socket, starts no second program, and the hosts check still runs.
# /usr/bin points at a fake here: the real Helium may be installed on this PC.
HELIUM="$BIN_DIR/helium-browser"
PROFILE="$TMP_DIR/config/net.imput.helium"
ASKED="$TMP_DIR/asked"
STARTED="$TMP_DIR/started"
mkdir -p "$TMP_DIR/usr" "$PROFILE"
sed -e "s|__HOSTS_INSTALL_SCRIPT__|$STUB_HOSTS|g" -e "s|/usr/bin/|$TMP_DIR/usr/|g" "$TARGET_SCRIPT" >"$HELIUM"
printf '#!/bin/bash\nprintf "%%s\\n" "$@" >%q\n' "$STARTED" >"$TMP_DIR/usr/helium-browser"
chmod +x "$HELIUM" "$TMP_DIR/usr/helium-browser"

# A Helium that answers one request with $1 and writes down what it was asked.
fake_helium() {
  rm -f "$PROFILE/SingletonSocket" "$ASKED" "$STARTED" "$HOSTS_MARKER"
  python3 - "$PROFILE/SingletonSocket" "$ASKED" "$1" <<'EOF' &
import socket, sys
s = socket.socket(socket.AF_UNIX)
s.bind(sys.argv[1])
s.listen()
s.settimeout(10)
c, _ = s.accept()
got = b""
while chunk := c.recv(4096):
    got += chunk
open(sys.argv[2], "wb").write(got.replace(b"\0", b"\n") + b"\n")
c.sendall(sys.argv[3].encode())
EOF
  helium_pid=$!
  for _ in {1..100}; do [[ -S $PROFILE/SingletonSocket ]] && return 0; sleep 0.05; done
  fail "the fake Helium did not start"
}
run_helium() {
  (cd "$TMP_DIR" && timeout "$RUN_TIMEOUT_SEC" "${run_env[@]}" "XDG_CONFIG_HOME=$TMP_DIR/config" "$HELIUM" "$@") ||
    fail "helium-browser $* exited $?"
}

fake_helium ACK
run_helium --new-window "https://example.org/a b"
wait "$helium_pid"
[[ $(cat "$ASKED") == "START"$'\n'"$TMP_DIR"$'\n'"helium"$'\n'"--new-window"$'\n'"https://example.org/a b" ]] ||
  fail "the running Helium was asked: $(cat "$ASKED")"
[[ ! -e $STARTED ]] || fail "a second Helium was started although one answered"
for _ in {1..100}; do [[ -f $HOSTS_MARKER ]] && break; sleep 0.05; done
[[ -f $HOSTS_MARKER ]] || fail "no hosts check after the window of a running Helium"

# 7. A Helium that is ending says SHUTDOWN: the normal start follows, hosts first.
fake_helium SHUTDOWN
run_helium https://example.org/
wait "$helium_pid"
grep -qx 'https://example.org/' "$STARTED" 2>/dev/null || fail "no start after SHUTDOWN"
[[ -f $HOSTS_MARKER ]] || fail "no hosts check before a normal start"

# 8. The socket file of a dead Helium: the normal start follows.
rm -f "$STARTED"
run_helium about:blank
grep -qx 'about:blank' "$STARTED" 2>/dev/null || fail "no start with a dead socket"

# 9. Other flags never go to the running Helium: a headless run or another
# profile is a browser of its own, and so is the hidden start.
for flag in --headless=new --user-data-dir=/x --no-startup-window; do
  fake_helium ACK
  run_helium "$flag" about:blank
  [[ ! -e $ASKED ]] || fail "$flag went to the running Helium"
  grep -qx -- "$flag" "$STARTED" 2>/dev/null || fail "$flag did not start a browser"
  kill "$helium_pid" 2>/dev/null || true
  wait "$helium_pid" 2>/dev/null || true
done

# 10. An app window with just a page of this PC does not wait for the hosts check,
# which still runs. Every other start waits, an address that only looks local too.
CHROMIUM="$BIN_DIR/chromium"
SLOW_HOSTS="$TMP_DIR/slow-hosts.sh"
printf '#!/bin/bash\nsleep 1\ntouch %q\n' "$HOSTS_MARKER" >"$SLOW_HOSTS"
sed -e "s|__HOSTS_INSTALL_SCRIPT__|$SLOW_HOSTS|g" -e "s|/usr/bin/|$TMP_DIR/usr/|g" "$TARGET_SCRIPT" >"$CHROMIUM"
printf '#!/bin/bash\n[[ -f %q ]] && echo after >%q || echo before >%q\n' \
  "$HOSTS_MARKER" "$STARTED" "$STARTED" >"$TMP_DIR/usr/chromium"
chmod +x "$SLOW_HOSTS" "$CHROMIUM" "$TMP_DIR/usr/chromium"
# starts <before|after> <args...>: the browser starts before or after the check.
starts() {
  local want=$1
  shift
  rm -f "$HOSTS_MARKER" "$STARTED"
  (cd "$TMP_DIR" && timeout "$RUN_TIMEOUT_SEC" "${run_env[@]}" "$CHROMIUM" "$@" >/dev/null 2>&1) || fail "chromium $* failed"
  [[ $(cat "$STARTED") == "$want" ]] || fail "chromium $*: started $(cat "$STARTED") the hosts check, not $want"
  for _ in {1..60}; do
    [[ -f $HOSTS_MARKER ]] && return
    sleep 0.1
  done
  fail "chromium $*: no hosts check"
}
starts before --app=http://127.0.0.1:8778/#/focus --user-data-dir=/x --class=tutor
starts before --app=http://localhost:8732
starts after --app=http://127.0.0.1:80@example.org/
starts after --app=http://localhost.example.org/
starts after --app=http://127.0.0.1:8778/ https://example.org/
starts after --app=http://127.0.0.1:8778/ --app=https://example.org/
starts after --user-data-dir=/x

echo "PASS: browser-preexec-wrapper"
