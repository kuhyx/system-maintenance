"""What is open right now: /proc, i3, tmux, Terminator's D-Bus, Claude's files."""

from __future__ import annotations

import json
import os
import re
import socket
import subprocess
import time
from pathlib import Path

from _session_resume_core import Proc, build_snapshot, i3_windows, transcript_busy


def run(argv: list[str], timeout: float = 5, env: dict | None = None) -> str | None:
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
            cg = (d / "cgroup").read_text().strip().split("::", 1)[-1]
        except (OSError, ValueError, IndexError):
            continue
        uuid, cwd = "", str(Path.home())
        try:  # KeePassXC hides these two from its own user
            env = (d / "environ").read_bytes().split(b"\0")
            uuid = next((e[16:].decode() for e in env if e.startswith(b"TERMINATOR_UUID=")), "")
            cwd = os.readlink(d / "cwd")
        except (OSError, ValueError):
            pass
        out[int(d.name)] = Proc(int(d.name), ppid, cmd, cwd, uuid, cg)
    return out


def tmux_clients(procs: dict[int, Proc]) -> dict[int, dict]:
    """tmux client pid -> its socket, session and the pid in the shown pane."""
    sockets = set()
    for p in procs.values():
        if p.cmdline and os.path.basename(p.cmdline[0]) == "tmux":
            opts = dict(zip(p.cmdline[1:], p.cmdline[2:], strict=False))
            name = opts.get("-L") or "default"
            sockets.add(opts.get("-S") or f"/tmp/tmux-{os.getuid()}/{name}")
    out: dict[int, dict] = {}
    for sock in sorted(sockets):
        text = run(["tmux", "-S", sock, "list-clients", "-F",
                     "#{client_pid} #{pane_pid} #{session_name}"]) or ""
        for line in text.splitlines():
            pid, pane, session = line.split(" ", 2)
            out[int(pid)] = {"socket": sock, "session": session, "pane": int(pane)}
    return out


def tmux_alive(sock: str, session: str) -> bool:
    return run(["tmux", "-S", sock, "has-session", "-t", f"={session}"]) is not None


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


def wait_for_local_server(argv: list[str], limit: float = 120, every: float = 0.5) -> bool:
    """Wait until the servers on this PC that a command line opens answer.

    After a boot the browser came up 20 s before the board it was to show and
    stayed on "Unable to connect" (2026-12-27).
    """
    until = time.monotonic() + limit
    for host, port in re.findall(r"\bhttps?://(127\.0\.0\.1|localhost):(\d+)", " ".join(argv)):
        while True:
            try:
                socket.create_connection((host, int(port)), timeout=2).close()
                break
            except (OSError, OverflowError):
                if time.monotonic() >= until:
                    return False
                time.sleep(every)
    return True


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
    out = run(["i3-msg", "-s", sock, "-t", "get_tree"])
    try:
        return json.loads(out) if out else None
    except ValueError:
        return None


def focused_workspace(sock: str) -> str | None:
    out = run(["i3-msg", "-s", sock, "-t", "get_workspaces"])
    try:
        return next((w["name"] for w in json.loads(out or "[]") if w.get("focused")), None)
    except (ValueError, KeyError, TypeError):
        return None


def window_pid(xid: int, env: dict) -> int | None:
    out = run(["xprop", "-id", str(xid), "_NET_WM_PID"], timeout=3, env=env) or ""
    m = re.search(r"= (\d+)", out)
    return int(m.group(1)) if m else None


def tray_pids(env: dict) -> list[int]:
    """Processes with an icon in i3bar's tray, left to right as xwininfo has them."""
    ids, bar = [], -1  # how deep the i3bar window stands that we are in
    for line in (run(["xwininfo", "-root", "-tree"], env=env) or "").splitlines():
        m = re.match(r"( +)(0x[0-9a-f]+) (.*)", line)
        if not m:
            continue
        depth = len(m.group(1))
        if ' "i3bar")' in m.group(3):
            bar = depth
        elif depth <= bar:
            bar = -1
        elif depth == bar + 3:  # a child is 3 deeper; deeper ones are parts of an icon
            ids.append(int(m.group(2), 16))
    pids = [window_pid(xid, env) for xid in ids]
    return [p for p in dict.fromkeys(pids) if p]


def terminator_terms() -> dict[str, dict]:
    names = run(["busctl", "--user", "list", "--no-legend", "--no-pager"]) or ""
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
                return json.loads(run(argv) or "")["data"][0]
            except (ValueError, KeyError, IndexError, TypeError):
                return None

        terminals = call("get_terminals")
        for uuid in terminals if isinstance(terminals, list) else []:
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
    procs = read_procs()
    return build_snapshot(wins, terminator_terms(), procs, read_sessions(), now=time.time(),
                          i3_pid=i3[1], clients=tmux_clients(procs), focused=focused_workspace(i3[0]),
                          tray=tray_pids(env))


def boot_time() -> float:
    """When this boot started (btime of /proc/stat)."""
    for line in Path("/proc/stat").read_text().splitlines():
        if line.startswith("btime "):
            return float(line.split()[1])
    raise OSError("no btime in /proc/stat")
