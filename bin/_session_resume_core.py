"""Pure part of session_resume: building the snapshot (the restore plan is in
_session_resume_plan.py).

No /proc, i3, D-Bus or process starts here (those are in session_resume.py),
so the tests can feed it fixtures.
"""

from __future__ import annotations

import json
import os
import re
import tempfile
from dataclasses import dataclass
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
# The night lockdown and away mode close the desktop on purpose: `close` saves
# this file just before, the next login reopens it (kuhy, 2026-12-23).
CLOSED_SNAPSHOT = STATE / "closed.json"
CLOSED_MAX_AGE = 14 * 86400
CLOSED_NOTE = ("The desktop was closed and this session was stopped mid-work; the PC kept "
               "running. Continue where you left off.")


def boot_skip(snap: dict | None, *, boot_time: float, planned: bool,
              closed: bool = False) -> str | None:
    """Why a boot restore must not reopen SNAP (None: go ahead).

    Only a snapshot from before this boot counts: one taken since is a GPU-fault
    restart, which gpu-hang-recover restores itself. A planned reboot restores
    its own file (planned-reboot.sh after-boot)."""
    if planned:
        return "a planned reboot restores this boot"
    if closed:
        return "the desktop was closed on purpose; the login reopens it"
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
              sessions: dict[int, dict], clients: dict[int, dict] | None = None) -> dict:
    """CLIENTS: tmux client pid -> {"socket", "session", "pane"} (tmux_clients).

    kuhy's `claude` runs in a tmux session that lives on when its window goes,
    so such a tab only has to attach again."""
    for pid in [shell, *descendants(kids, shell)]:
        at = (clients or {}).get(pid)
        if at:
            inner = tab_entry(procs, kids, at["pane"], sessions) if at["pane"] in procs else {}
            return {"cwd": procs[shell].cwd, "claude": inner.get("claude"),
                    "busy": inner.get("busy", False),
                    "tmux": {"socket": at["socket"], "session": at["session"]}}
        s = sessions.get(pid)
        if s and s.get("kind") == "interactive" and s.get("entrypoint") != "sdk-cli":
            return {"cwd": s.get("cwd") or procs[pid].cwd, "claude": s.get("sessionId"),
                    "busy": s.get("status") == "busy"}
    return {"cwd": procs[shell].cwd, "claude": None, "busy": False}


def split_cmdline(cmd: list[str], exists: Callable[[str], bool] = os.path.exists) -> list[str]:
    """Chromium-family browsers rewrite /proc/PID/cmdline as one string."""
    if not (len(cmd) == 1 and " " in cmd[0] and not exists(cmd[0])):
        return cmd
    out: list[str] = []
    for word in cmd[0].split(" "):
        # "--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE localhost" is one
        # argument: a word that is no flag, address or file belongs to the flag.
        if (out and out[-1].startswith("--") and "=" in out[-1] and not word.startswith("-")
                and "://" not in word and not word.startswith("/")):
            out[-1] += f" {word}"
        else:
            out.append(word)
    return out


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
                   sessions: dict[int, dict], *, now: float, i3_pid: int | None,
                   clients: dict[int, dict] | None = None, focused: str | None = None,
                   tray: list[int] | None = None) -> dict:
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
        tabs = [tab_entry(procs, kids, shells[u], sessions, clients) for u in uuids if u in shells]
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

    seen: dict[int, dict] = {}
    for w in windows:
        if w.wm_class in SKIP_CLASSES or w.wm_class == "Terminator" or w.pid is None:
            continue
        p = procs.get(w.pid)
        if p is None or p.cgroup.endswith(".service") or not p.cmdline:
            continue
        if w.pid in seen:  # one process, more windows: where each one was
            seen[w.pid].setdefault("others", []).append({"title": w.title, "workspace": w.workspace})
            continue
        seen[w.pid] = {"kind": "app", "workspace": w.workspace, "wm_class": w.wm_class,
                       "cmdline": split_cmdline(p.cmdline), "cwd": p.cwd, "pid": w.pid,
                       "title": w.title}
        out.append(seen[w.pid])

    # An app that only shows an icon in the tray (Vesktop, flameshot).
    for pid in tray or []:
        p = procs.get(pid)
        if pid not in seen and p and p.cmdline and not p.cgroup.endswith(".service"):
            out.append({"kind": "tray", "cmdline": split_cmdline(p.cmdline), "cwd": p.cwd})

    return {"taken": now, "i3_pid": i3_pid, "focused": focused, "windows": out,
            "pyg": any(w.wm_class == PYG_CLASS for w in windows)}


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
