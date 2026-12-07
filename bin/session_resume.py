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
  process. Windows of user services are skipped (their units restart them).
- The pacman-yay-gui window: reopened through its launcher (its backend is
  a user unit and lives through the restart).

Each comes back on the i3 workspace it was on.

  session-resume snapshot [--every SECONDS]   save the snapshot (loop)
  session-resume restore                      wait for the new i3, reopen

A planned reboot (planned-reboot.sh) saves its own file instead:
  snapshot --out FILE --note TEXT --max-age SECONDS [--merge-busy]
  restore --snapshot FILE

After a boot nobody planned (power cut, crash, curfew shutdown), the user
unit session-resume-boot-restore runs, once per boot:
  restore --boot   reopen the snapshot taken before this boot (<= 1 day old),
                   busy Claude sessions told the PC restarted; skipped when a
                   planned reboot owns the boot
gpu-hang-recover runs `snapshot` just before the restart and `restore`
(as a user unit) after the new login. The snapshot lives in
~/.local/state/session-resume/snapshot.json; `restore` ignores one older
than MAX_AGE. The pure part is in _session_resume_core.py.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Callable

from _session_resume_core import (  # noqa: F401  (re-exported for the tests)
    MAX_AGE,
    STATE,
    SNAPSHOT,
    PYG_CLASS,
    SKIP_CLASSES,
    CONTINUE,
    BOOT_SNAPSHOT,
    BOOT_MAX_AGE,
    BOOT_NOTE,
    boot_skip,
    Proc,
    I3Window,
    Step,
    norm_title,
    children_of,
    descendants,
    terminal_shells,
    tab_entry,
    split_cmdline,
    transcript_busy,
    i3_windows,
    build_snapshot,
    tab_command,
    terminator_json,
    restore_plan,
    merge_busy,
    save,
    load,
)


# ---- system I/O ------------------------------------------------------------


def _run(argv: list[str], timeout: float = 5, env: dict | None = None) -> str | None:
    try:
        r = subprocess.run(argv, capture_output=True, text=True, timeout=timeout, env=env)
    except (OSError, subprocess.SubprocessError):
        return None
    return r.stdout if r.returncode == 0 else None


def read_procs() -> dict[int, Proc]:
    uid = os.getuid()
    out: dict[int, Proc] = {}
    for d in Path("/proc").iterdir():
        if not d.name.isdigit():
            continue
        try:
            if d.stat().st_uid != uid:
                continue
            stat = (d / "stat").read_text()
            ppid = int(stat[stat.rindex(")") + 2:].split()[1])
            cmd = [a for a in (d / "cmdline").read_bytes().decode(errors="replace").split("\0") if a]
            env = (d / "environ").read_bytes().split(b"\0")
            uuid = next((e[16:].decode() for e in env if e.startswith(b"TERMINATOR_UUID=")), "")
            cg = (d / "cgroup").read_text().strip().split("::", 1)[-1]
            cwd = os.readlink(d / "cwd")
        except (OSError, ValueError, IndexError):
            continue
        out[int(d.name)] = Proc(int(d.name), ppid, cmd, cwd, uuid, cg)
    return out


def read_sessions() -> dict[int, dict]:
    out: dict[int, dict] = {}
    for f in (Path.home() / ".claude/sessions").glob("*.json"):
        try:
            s = json.loads(f.read_text())
            out[int(s["pid"])] = s
        except (OSError, ValueError, KeyError, TypeError):
            continue
        # The session file says "busy" even when idle: ask the transcript.
        s["status"] = "busy" if transcript_busy(read_transcript_tail(s.get("sessionId"))) else "idle"
    return out


def read_transcript_tail(session_id: str | None, size: int = 256 * 1024) -> list[dict]:
    if not session_id:
        return []
    for f in (Path.home() / ".claude/projects").glob(f"*/{session_id}.jsonl"):
        try:
            with f.open("rb") as fh:
                fh.seek(max(0, f.stat().st_size - size))
                raw = fh.read().decode(errors="replace").splitlines()[1:]
        except OSError:
            return []
        out = []
        for line in raw:
            try:
                out.append(json.loads(line))
            except ValueError:
                continue
        return out
    return []


def live_i3() -> tuple[str, int] | None:
    """(socket, pid) of the running i3, newest first."""
    d = Path(f"/run/user/{os.getuid()}/i3")
    best: tuple[str, int] | None = None
    for s in d.glob("ipc-socket.*"):
        try:
            pid = int(s.name.rsplit(".", 1)[1])
            if Path(f"/proc/{pid}/comm").read_text().strip() != "i3":
                continue
        except (OSError, ValueError):
            continue
        if best is None or pid > best[1]:
            best = (str(s), pid)
    return best


def x_env(i3_pid: int) -> dict[str, str]:
    """This environment plus DISPLAY/XAUTHORITY of the running i3."""
    env = dict(os.environ)
    try:
        for e in Path(f"/proc/{i3_pid}/environ").read_bytes().split(b"\0"):
            k, _, v = e.decode(errors="replace").partition("=")
            if k in ("DISPLAY", "XAUTHORITY"):
                env[k] = v
    except OSError:
        pass
    return env


def i3_tree(sock: str) -> dict | None:
    out = _run(["i3-msg", "-s", sock, "-t", "get_tree"])
    try:
        return json.loads(out) if out else None
    except ValueError:
        return None


def window_pid(xid: int, env: dict) -> int | None:
    out = _run(["xprop", "-id", str(xid), "_NET_WM_PID"], timeout=3, env=env) or ""
    m = re.search(r"= (\d+)", out)
    return int(m.group(1)) if m else None


def terminator_terms() -> dict[str, dict]:
    names = _run(["busctl", "--user", "list", "--no-legend", "--no-pager"]) or ""
    out: dict[str, dict] = {}
    for line in names.splitlines():
        name = line.split()[0] if line.split() else ""
        if not name.startswith("net.tenshu.Terminator2"):
            continue

        def call(method: str, *args: str) -> object:
            argv = ["busctl", "--user", "--json=short", "call", name, "/net/tenshu/Terminator2",
                    name, method]
            if args:
                argv += ["v", "s", *args]
            try:
                return json.loads(_run(argv) or "")["data"][0]
            except (ValueError, KeyError, IndexError, TypeError):
                return None

        for uuid in call("get_terminals") or []:
            out[uuid] = {"window": call("get_window", uuid) or uuid,
                         "title": call("get_window_title", uuid) or ""}
    return out


def take_snapshot() -> dict | None:
    i3 = live_i3()
    tree = i3_tree(i3[0]) if i3 else None
    if not i3 or tree is None:
        return None  # keep the last good snapshot
    env = x_env(i3[1])
    wins = i3_windows(tree, lambda xid: window_pid(xid, env))
    return build_snapshot(wins, terminator_terms(), read_procs(), read_sessions(),
                          now=time.time(), i3_pid=i3[1])


def _window_ids(sock: str, cls: str | None) -> set[int]:
    tree = i3_tree(sock)
    return {w.xid for w in i3_windows(tree, lambda _x: None) if cls is None or w.wm_class == cls} \
        if tree else set()


def own_scope(argv: list[str], env: dict) -> list[str]:
    """argv started in a systemd user scope of its own, when systemd-run is there.

    restore runs as a user service (gpu-hang-recover, planned-reboot). When it
    ends, systemd stops whatever is left in the service's cgroup: on
    2026-12-07 22:06 that closed the Terminator windows restore had just
    opened. A scope outside the service keeps them.
    """
    run = shutil.which("systemd-run")
    if not run or not env.get("XDG_RUNTIME_DIR"):
        return list(argv)
    return [run, "--user", "--scope", "--collect", "--quiet",
            f"--description=session-resume: {os.path.basename(argv[0])}", "--", *argv]


def run_step(step: Step, sock: str, env: dict, log: Callable[[str], None]) -> None:
    if step.workspace:
        _run(["i3-msg", "-s", sock, "workspace", step.workspace])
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
                _run(["i3-msg", "-s", sock, f"[id={min(new)}] move to workspace {step.workspace}"])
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
    plan = restore_plan(snap, now=time.time(), shell=shell)
    if not plan:
        log("snapshot too old; nothing to restore")
    env = x_env(i3[1])
    for step in plan:
        run_step(step, i3[0], env, log)
    path.rename(path.with_suffix(".restored.json"))
    for f in STATE.glob("layout-*.json"):
        if time.time() - f.stat().st_mtime > 60:
            f.unlink(missing_ok=True)
    return 0


PLANNED_PENDING = Path("/var/lib/session-resume/reboot-pending")


def boot_time() -> float:
    """When this boot started (btime of /proc/stat)."""
    for line in Path("/proc/stat").read_text().splitlines():
        if line.startswith("btime "):
            return float(line.split()[1])
    raise OSError("no btime in /proc/stat")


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
    reason = boot_skip(snap, boot_time=booted, planned=planned_reboot(booted))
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
    a = ap.parse_args(argv)

    def log(msg: str) -> None:
        print(f"session-resume: {msg}", file=sys.stderr, flush=True)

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
