"""Pure part of session_resume: snapshot building and the restore plan.

No /proc, i3, D-Bus or process starts here (those are in session_resume.py),
so the tests can feed it fixtures.
"""

from __future__ import annotations

import json
import os
import re
import shlex
import shutil
import tempfile
from dataclasses import dataclass, field
from pathlib import Path
from typing import Callable

MAX_AGE = 15 * 60
STATE = Path(os.environ.get("XDG_STATE_HOME", Path.home() / ".local/state")) / "session-resume"
SNAPSHOT = STATE / "snapshot.json"
PYG_CLASS = "pacman-yay-gui"
SKIP_CLASSES = {"i3bar", PYG_CLASS}
CONTINUE = ("The display restarted (GPU fault recovery) and this session was "
            "killed mid-work. Continue where you left off.")
# Restore at login after a boot nobody planned (power cut, crash, a curfew
# shutdown): kuhy typed "pc got shut down, continue" into ~22 sessions.
BOOT_SNAPSHOT = STATE / "boot.json"
BOOT_MAX_AGE = 24 * 3600
BOOT_NOTE = ("The PC shut down or restarted (not planned) and this session was stopped "
             "mid-work. Continue where you left off; first check that what you had "
             "running (builds, servers, jobs) is still running.")


def boot_skip(snap: dict | None, *, boot_time: float, planned: bool) -> str | None:
    """Why a boot restore must not reopen SNAP (None: go ahead).

    Only a snapshot from before this boot counts: one taken since is a GPU-fault
    restart, which gpu-hang-recover restores itself. A planned reboot restores
    its own file (planned-reboot.sh after-boot)."""
    if planned:
        return "a planned reboot restores this boot"
    if not snap:
        return "no snapshot from before this boot"
    if snap.get("taken", 0) >= boot_time:
        return "the snapshot is from this boot"
    if boot_time - snap.get("taken", 0) > BOOT_MAX_AGE:
        return "the snapshot is older than a day"
    return None


@dataclass(frozen=True)
class Proc:
    pid: int
    ppid: int
    cmdline: list[str]
    cwd: str
    term_uuid: str = ""
    cgroup: str = ""


@dataclass(frozen=True)
class I3Window:
    xid: int
    workspace: str | None
    wm_class: str
    title: str
    pid: int | None


@dataclass
class Step:
    kind: str  # terminator | app | pyg
    workspace: str | None
    argv: list[str]
    cwd: str | None = None
    wait_class: str | None = None
    payload: dict = field(default_factory=dict)


# ---- snapshot (pure) -------------------------------------------------------


def norm_title(title: str) -> str:
    """A window title without the leading status glyphs Claude Code cycles."""
    return re.sub(r"^[^\w]+", "", title).strip().lower()


def children_of(procs: dict[int, Proc]) -> dict[int, list[int]]:
    kids: dict[int, list[int]] = {}
    for p in sorted(procs.values(), key=lambda p: p.pid):
        kids.setdefault(p.ppid, []).append(p.pid)
    return kids


def descendants(kids: dict[int, list[int]], pid: int) -> list[int]:
    out, todo = [], list(kids.get(pid, []))
    while todo:
        c = todo.pop(0)
        out.append(c)
        todo.extend(kids.get(c, []))
    return out


def terminal_shells(procs: dict[int, Proc]) -> dict[str, int]:
    """TERMINATOR_UUID -> the terminal's top process (its parent lacks the uuid).

    A child of Terminator itself wins over an orphan that kept the uuid in its
    environment (2026-12-13: an Xvfb started from a Claude tab outlived its
    parent, was reparented to init, had a lower pid than the tab's shell and
    hid the tab's Claude session from the planned-reboot snapshot).
    """
    shells: dict[str, int] = {}
    orphans: dict[str, int] = {}
    for p in sorted(procs.values(), key=lambda p: p.pid):
        if not p.term_uuid:
            continue
        parent = procs.get(p.ppid)
        if parent is not None and parent.term_uuid == p.term_uuid:
            continue
        if parent is not None and any("terminator" in a for a in parent.cmdline[:2]):
            shells.setdefault(p.term_uuid, p.pid)
        else:
            orphans.setdefault(p.term_uuid, p.pid)
    return {**orphans, **shells}


def tab_entry(procs: dict[int, Proc], kids: dict[int, list[int]], shell: int,
              sessions: dict[int, dict]) -> dict:
    for pid in [shell, *descendants(kids, shell)]:
        s = sessions.get(pid)
        if s and s.get("kind") == "interactive" and s.get("entrypoint") != "sdk-cli":
            return {"cwd": s.get("cwd") or procs[pid].cwd, "claude": s.get("sessionId"),
                    "busy": s.get("status") == "busy"}
    return {"cwd": procs[shell].cwd, "claude": None, "busy": False}


def split_cmdline(cmd: list[str], exists: Callable[[str], bool] = os.path.exists) -> list[str]:
    """Chromium-family browsers rewrite /proc/PID/cmdline as one string."""
    if len(cmd) == 1 and " " in cmd[0] and not exists(cmd[0]):
        return cmd[0].split(" ")
    return cmd


def transcript_busy(entries: list[dict]) -> bool:
    """True when the last turn of a Claude transcript was cut off mid-work."""
    for e in reversed(entries):
        if e.get("type") not in ("user", "assistant") or e.get("isSidechain"):
            continue
        msg = e.get("message") or {}
        content = msg.get("content")
        blocks = content if isinstance(content, list) else [{"type": "text", "text": content or ""}]
        if e["type"] == "assistant":
            return any(b.get("type") == "tool_use" for b in blocks if isinstance(b, dict))
        texts = [b.get("text", "") for b in blocks if isinstance(b, dict) and b.get("type") == "text"]
        return not any(t.startswith("[Request interrupted") for t in texts)
    return False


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


def i3_windows(tree: dict, pid_of: Callable[[int], int | None]) -> list[I3Window]:
    out: list[I3Window] = []

    def walk(n: dict, ws: str | None) -> None:
        if n.get("type") == "workspace":
            ws = n.get("name")
        if n.get("window"):
            cls = (n.get("window_properties") or {}).get("class") or ""
            out.append(I3Window(n["window"], ws, cls, n.get("name") or "", pid_of(n["window"])))
        for c in n.get("nodes", []) + n.get("floating_nodes", []):
            walk(c, ws)

    walk(tree, None)
    return out


def build_snapshot(windows: list[I3Window], terms: dict[str, dict], procs: dict[int, Proc],
                   sessions: dict[int, dict], *, now: float, i3_pid: int | None) -> dict:
    kids = children_of(procs)
    shells = terminal_shells(procs)
    out: list[dict] = []

    # Terminator: terminals grouped by their window (D-Bus order), each window
    # matched to an i3 window by title for its workspace.
    groups: dict[str, list[str]] = {}
    for uuid, info in terms.items():
        groups.setdefault(info["window"], []).append(uuid)
    free = [w for w in windows if w.wm_class == "Terminator"]
    for uuids in groups.values():
        tabs = [tab_entry(procs, kids, shells[u], sessions) for u in uuids if u in shells]
        if not tabs:
            continue
        want = norm_title(terms[uuids[0]]["title"])
        hit = next((w for w in free if norm_title(w.title) == want), None)
        if hit:
            free.remove(hit)
        out.append({"kind": "terminator", "workspace": hit.workspace if hit else None, "tabs": tabs})
    # Titles change all the time (D-Bus and i3 are read a moment apart): one
    # unmatched saved window and one unmatched i3 window are the same one.
    lost = [w for w in out if w["kind"] == "terminator" and w["workspace"] is None]
    if len(lost) == 1 and len(free) == 1:
        lost[0]["workspace"] = free[0].workspace

    seen: set[int] = set()
    for w in windows:
        if w.wm_class in SKIP_CLASSES or w.wm_class == "Terminator" or w.pid is None:
            continue
        p = procs.get(w.pid)
        if p is None or w.pid in seen or p.cgroup.endswith(".service") or not p.cmdline:
            continue
        seen.add(w.pid)
        out.append({"kind": "app", "workspace": w.workspace, "wm_class": w.wm_class,
                    "cmdline": split_cmdline(p.cmdline), "cwd": p.cwd})

    return {"taken": now, "i3_pid": i3_pid, "windows": out,
            "pyg": any(w.wm_class == PYG_CLASS for w in windows)}


# ---- restore (pure) --------------------------------------------------------


def tab_command(tab: dict, shell: str, note: str = CONTINUE) -> str:
    cd = f"cd {shlex.quote(tab['cwd'])} 2>/dev/null"
    if not tab.get("claude"):
        return f"{cd}; exec {shell} -i"
    inner = f"claude --resume {shlex.quote(tab['claude'])}"
    if tab.get("busy"):
        inner += f" {shlex.quote(note)}"
    return f"{cd}; {shell} -ic {shlex.quote(inner)}; exec {shell} -i"


def terminator_json(win: dict, shell: str, note: str = CONTINUE) -> dict:
    """A Terminator --config-json layout: one tab per saved terminal."""
    tabs = win["tabs"]
    label = lambda t: os.path.basename(t["cwd"].rstrip("/")) or t["cwd"]  # noqa: E731
    if len(tabs) == 1:
        return {"layout": {label(tabs[0]): [{"command": tab_command(tabs[0], shell, note)}]}}
    return {"layout": {f"{i} {label(t)}": [{"command": tab_command(t, shell, note)}]
                       for i, t in enumerate(tabs, 1)}}


def merge_busy(old: dict | None, new: dict) -> dict:
    """A Claude session busy in OLD stays busy in NEW (planned reboot, 2026-12-07:
    a session told to wrap up may end its turn before the last snapshot, yet
    it should still be told to go on after the reboot)."""
    was = {t["claude"] for w in (old or {}).get("windows", []) if w.get("kind") == "terminator"
           for t in w["tabs"] if t.get("claude") and t.get("busy")}
    for w in new.get("windows", []):
        for t in w.get("tabs", []) if w.get("kind") == "terminator" else []:
            if t.get("claude") in was:
                t["busy"] = True
    return new


def restore_plan(snap: dict, *, now: float, shell: str) -> list[Step]:
    """A snapshot may carry its own "max_age" (s) and "note" for busy Claude
    sessions (planned reboot); else MAX_AGE and CONTINUE (display restart)."""
    if now - snap.get("taken", 0) > snap.get("max_age", MAX_AGE):
        return []
    note = snap.get("note", CONTINUE)
    steps: list[Step] = []
    for w in snap.get("windows", []):
        if w["kind"] == "terminator":
            steps.append(Step("terminator", w["workspace"], ["terminator"], wait_class="Terminator",
                              payload=terminator_json(w, shell, note)))
        elif w["kind"] == "app":
            steps.append(Step("app", w["workspace"], w["cmdline"], cwd=w.get("cwd"),
                              wait_class=w.get("wm_class")))
    if snap.get("pyg"):
        steps.append(Step("pyg", None, ["pacman-yay-gui"]))
    return steps


def save(snap: dict, path: Path = SNAPSHOT) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=path.parent, prefix=".snap-")
    with os.fdopen(fd, "w") as f:
        json.dump(snap, f, indent=1)
    os.replace(tmp, path)


def load(path: Path = SNAPSHOT) -> dict | None:
    try:
        return json.loads(path.read_text())
    except (OSError, ValueError):
        return None
