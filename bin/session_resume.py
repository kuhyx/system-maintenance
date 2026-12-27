#!/usr/bin/env python3
"""Save the open windows of the X session and reopen them after a restart.

gpu-hang-recover restarts the display manager when nouveau kills Xorg's GPU
channel (2026-12-07, twice). That ends every window of the session. This
script keeps a snapshot of what was open and brings it back after the new
login:

- Terminator windows: one window per saved window, one tab per terminal,
  each in its folder. A terminal that ran Claude resumes that session
  (`claude --resume`), and a session that was busy is told to continue.
- Other app windows (a browser): their command line again, once per
  process, as soon as the server on this PC that it opens answers. Windows
  of user services are skipped (their units restart them).
- Apps with only an icon in the tray, unless the login started them itself.
- The pacman-yay-gui window: reopened through its launcher (its backend is
  a user unit and lives through the restart).

Each comes back on the i3 workspace it was on; one on leetcode-guard's exercise
screen comes back on a free number, as that screen does not.

  session-resume snapshot [--every SECONDS]   save the snapshot (loop)
  session-resume restore                      wait for the new i3, reopen

A planned reboot (planned-reboot.sh) saves its own file instead:
  snapshot --out FILE --note TEXT --max-age SECONDS [--merge-busy]
  restore --snapshot FILE
  unwarned --notice-id ID --grace SECONDS   (_session_resume_unwarned.py)

After a boot nobody planned (power cut, crash, curfew shutdown), the user
unit session-resume-boot-restore runs, once per boot:
  restore --boot   reopen the snapshot taken before this boot (<= 1 day old),
                   busy Claude sessions told the PC restarted; skipped when a
                   planned reboot owns the boot
The night lockdown and away mode close the desktop on purpose, also while
kuhy uses it (2026-12-23). Claude sessions in tmux work on; then:
  close              just before: save closed.json, end the browsers cleanly
  background         just after: a busy Claude session that ran outside tmux
                     goes on in the board's tmux, with no window
  restore --closed   at login (i3 config): reopen closed.json if it is there

gpu-hang-recover runs `snapshot` just before the restart and `restore`
(as a user unit) after the new login. The snapshot lives in
~/.local/state/session-resume/snapshot.json; `restore` ignores one older
than MAX_AGE. The pure part is in _session_resume_core.py (snapshot) and
_session_resume_plan.py (restore); _session_resume_io.py reads the system.
"""

from __future__ import annotations

import argparse
import json
import os
import shlex
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Callable

from _session_resume_closed import background, close, forget
from _session_resume_core import (
    BOOT_MAX_AGE,
    BOOT_NOTE,
    BOOT_SNAPSHOT,
    CLOSED_SNAPSHOT,
    SNAPSHOT,
    STATE,
    boot_skip,
    i3_windows,
    load,
    norm_title,
    save,
)
from _session_resume_io import (
    boot_time,
    i3_tree,
    live_i3,
    read_procs,
    read_sessions,
    run,
    take_snapshot,
    tmux_alive,
    wait_for_local_server,
    x_env,
)
from _session_resume_plan import (
    Step,
    merge_busy,
    own_scope,
    restore_plan,
    without_dead_tmux,
    without_hold_workspaces,
)
from _session_resume_unwarned import check_unwarned


def _window_ids(sock: str, cls: str | None) -> set[int]:
    tree = i3_tree(sock)
    return {w.xid for w in i3_windows(tree, lambda _x: None) if cls is None or w.wm_class == cls} \
        if tree else set()


def move_by_title(places: list[dict], cls: str | None, sock: str) -> None:
    """Put the windows of one process back where each was, told apart by title."""
    todo = [p for p in places if p["workspace"]]
    for _ in range(20):
        time.sleep(0.5)
        for w in i3_windows(i3_tree(sock) or {}, lambda _x: None):
            hit = next((p for p in todo if w.wm_class == cls
                        and norm_title(p["title"]) == norm_title(w.title)), None)
            if hit:
                todo.remove(hit)
                run(["i3-msg", "-s", sock, f"[id={w.xid}] move to workspace {hit['workspace']}"])
        if not todo:
            return


def run_step(step: Step, sock: str, env: dict, log: Callable[[str], None]) -> None:
    if not wait_for_local_server(step.argv):
        log(f"{step.argv[0]}: the server on this PC that it opens does not answer; opening it anyway")
    if step.workspace:
        run(["i3-msg", "-s", sock, "workspace", step.workspace])
    before = _window_ids(sock, step.wait_class)
    argv = list(step.argv)
    if step.kind == "terminator":
        STATE.mkdir(parents=True, exist_ok=True)
        fd, path = tempfile.mkstemp(dir=STATE, prefix="layout-", suffix=".json")
        with os.fdopen(fd, "w") as f:
            json.dump(step.payload, f)
        argv += ["--config-json", path]
    cwd = step.cwd if step.cwd and os.path.isdir(step.cwd) else str(Path.home())
    try:
        subprocess.Popen(own_scope(argv, env), cwd=cwd, env=env, start_new_session=True,
                         stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    except OSError as e:
        log(f"could not start {argv[0]}: {e}")
        return
    log(f"started {shlex.join(argv)} on workspace {step.workspace}")
    if not step.wait_class:
        return
    for _ in range(40):
        new = _window_ids(sock, step.wait_class) - before
        if new:
            if step.workspace:
                run(["i3-msg", "-s", sock, f"[id={min(new)}] move to workspace {step.workspace}"])
            if step.payload.get("places"):
                move_by_title(step.payload["places"], step.wait_class, sock)
            return
        time.sleep(0.5)
    log(f"no new {step.wait_class} window appeared")


def restore(log: Callable[[str], None], path: Path = SNAPSHOT) -> int:
    snap = load(path)
    if not snap:
        log("no snapshot")
        return 0
    old = snap.get("i3_pid")
    i3 = None
    for _ in range(180):  # the new login may still be starting
        i3 = live_i3()
        if i3 and i3[1] != old:
            break
        time.sleep(1)
    else:
        log("no new i3 session appeared")
        return 1
    time.sleep(5)  # let the i3 autostart settle first
    shell = os.environ.get("SHELL") or "/bin/bash"
    without_dead_tmux(snap, tmux_alive, rebooted=snap.get("taken", 0) < boot_time())
    without_hold_workspaces(snap)
    plan = restore_plan(snap, now=time.time(), shell=shell)
    if not plan:
        log("snapshot too old; nothing to restore")
    env = x_env(i3[1])
    there = {w.wm_class for w in i3_windows(i3_tree(i3[0]) or {}, lambda _x: None)}
    for step in plan:
        if step.kind == "tray" and any(p.cmdline in (step.payload["was"], step.argv)
                                       for p in read_procs().values()):
            log(f"{step.argv[0]} runs already (autostart)")
            continue
        if step.kind == "app" and step.wait_class in there:
            log(f"{step.wait_class} is open already (autostart)")
            continue
        run_step(step, i3[0], env, log)
    if snap.get("focused"):
        run(["i3-msg", "-s", i3[0], "workspace", snap["focused"]])
    path.rename(path.with_suffix(".restored.json"))
    for f in STATE.glob("layout-*.json"):
        if time.time() - f.stat().st_mtime > 60:
            f.unlink(missing_ok=True)
    return 0


PLANNED_PENDING = Path("/var/lib/session-resume/reboot-pending")


def boot_id() -> str:
    return Path("/proc/sys/kernel/random/boot_id").read_text().strip()


def claim_boot_snapshot(booted: float) -> None:
    """Move a snapshot taken before this boot to BOOT_SNAPSHOT, before the
    snapshot loop of the new login overwrites it. Both the loop and
    `restore --boot` call this; the rename is atomic, so one of them wins."""
    snap = load(SNAPSHOT)
    if snap and snap.get("taken", 0) < booted:
        try:
            os.rename(SNAPSHOT, BOOT_SNAPSHOT)
        except FileNotFoundError:
            pass


def planned_reboot(booted: float) -> bool:
    """planned-reboot.sh owns this boot: its mark, or its file not yet restored
    or restored since this boot."""
    done = STATE / "reboot.restored.json"
    return (PLANNED_PENDING.exists() or (STATE / "reboot.json").exists()
            or (done.exists() and done.stat().st_ctime >= booted))  # rename sets ctime, keeps mtime


def restore_boot(log: Callable[[str], None]) -> int:
    """At login, once per boot: reopen the session a boot nobody planned ended."""
    marker = STATE / f"boot-{boot_id()}.done"
    if marker.exists():
        log("already ran for this boot")
        return 0
    STATE.mkdir(parents=True, exist_ok=True)
    for old in STATE.glob("boot-*.done"):
        old.unlink(missing_ok=True)
    marker.touch()
    booted = boot_time()
    claim_boot_snapshot(booted)
    snap = load(BOOT_SNAPSHOT)
    reason = boot_skip(snap, boot_time=booted, planned=planned_reboot(booted),
                       closed=CLOSED_SNAPSHOT.exists())
    if reason:
        log(f"boot restore skipped: {reason}")
        if BOOT_SNAPSHOT.exists():
            BOOT_SNAPSHOT.rename(BOOT_SNAPSHOT.with_suffix(".skipped.json"))
        return 0
    assert snap is not None
    snap["note"] = BOOT_NOTE
    snap["max_age"] = BOOT_MAX_AGE
    save(snap, BOOT_SNAPSHOT)
    log("reopening the session from before this boot")
    return restore(log, BOOT_SNAPSHOT)


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(prog="session-resume", description=__doc__.split("\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    sp = sub.add_parser("snapshot")
    sp.add_argument("--every", type=float, default=0)
    sp.add_argument("--out", type=Path, default=SNAPSHOT, help="planned reboot: its own file")
    sp.add_argument("--note", help="what busy Claude sessions are told after the restore")
    sp.add_argument("--max-age", type=float, help="seconds the snapshot stays good")
    sp.add_argument("--merge-busy", action="store_true",
                    help="a session busy in the --out file already stays busy")
    rp = sub.add_parser("restore")
    rp.add_argument("--snapshot", type=Path, default=SNAPSHOT)
    rp.add_argument("--boot", action="store_true",
                    help="at login: reopen the session a boot nobody planned ended (once per boot)")
    rp.add_argument("--closed", action="store_true",
                    help="at login: reopen the desktop that `close` saved, if there is one")
    cp = sub.add_parser("close", help="save the desktop, about to be closed on purpose")
    how = cp.add_mutually_exclusive_group()
    how.add_argument("--keep", action="store_true",
                     help="it is only hidden and runs on: save it, but end no browser")
    how.add_argument("--forget", action="store_true", help="it is back by itself: drop the saved copy")
    sub.add_parser("background", help="after it closed: busy Claude sessions go on in tmux")
    up = sub.add_parser("unwarned")
    up.add_argument("--notice-id", required=True)
    up.add_argument("--grace", type=float, default=120)
    a = ap.parse_args(argv)

    def log(msg: str) -> None:
        print(f"session-resume: {msg}", file=sys.stderr, flush=True)

    if a.cmd == "unwarned":
        return check_unwarned(a.notice_id, a.grace, read_sessions)
    if a.cmd == "close":
        return forget(log) if a.forget else close(log, a.keep)
    if a.cmd == "background":
        return background(log)
    if a.cmd == "restore" and a.closed:
        return restore(log, CLOSED_SNAPSHOT) if CLOSED_SNAPSHOT.exists() else 0
    if a.cmd == "restore":
        return restore_boot(log) if a.boot else restore(log, a.snapshot)
    while True:
        snap = take_snapshot()
        if snap is not None:
            if a.merge_busy:
                snap = merge_busy(load(a.out), snap)
            if a.note:
                snap["note"] = a.note
            if a.max_age:
                snap["max_age"] = a.max_age
            if a.out == SNAPSHOT:
                try:
                    claim_boot_snapshot(boot_time())
                except OSError:
                    pass
            save(snap, a.out)
        elif not a.every:
            log("no i3 answered; kept the last snapshot")
            return 1
        if not a.every:
            return 0
        time.sleep(a.every)


if __name__ == "__main__":
    sys.exit(main())
