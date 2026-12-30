"""Pure part of session_resume: from a snapshot to the commands that reopen it."""

from __future__ import annotations

import os
import shlex
import shutil
from dataclasses import dataclass, field
from typing import Callable

from _session_resume_core import CONTINUE, MAX_AGE

CHROMIUMS = ("chrom", "helium", "brave", "vivaldi", "thorium", "edge")


@dataclass
class Step:
    kind: str  # terminator | app | tray | pyg
    workspace: str | None
    argv: list[str]
    cwd: str | None = None
    wait_class: str | None = None
    payload: dict = field(default_factory=dict)


def is_chromium(cmd: list[str]) -> bool:
    return bool(cmd) and any(n in os.path.basename(cmd[0]).lower() for n in CHROMIUMS)


# Started without this, it opens its window although it sat in the tray.
TRAY_FLAG = {"vesktop": "--start-minimized"}


def tray_cmdline(cmd: list[str], *, window: bool) -> list[str]:
    """CMD, starting in the tray or (WINDOW) with its window."""
    flag = TRAY_FLAG.get(os.path.basename(cmd[0]))
    if not flag:
        return cmd
    rest = [a for a in cmd if a != flag]
    return rest if window else [*rest, flag]


def reopen_cmdline(cmd: list[str]) -> list[str]:
    """CMD, and a Chromium-family browser told to bring its last tabs back.

    Not for an --app=URL window: that one names its page itself. Without the
    flag of helium_resident.py that starts it hidden: here its window was open."""
    flag = "--restore-last-session"
    if is_chromium(cmd):
        cmd = [a for a in cmd if a != "--no-startup-window"]
    if not is_chromium(cmd) or flag in cmd or any(a.startswith("--app=") for a in cmd):
        return cmd
    return [cmd[0], flag, *cmd[1:]]


def without_games(windows: list[dict]) -> list[dict]:
    """WINDOWS without the games, and Steam once, started plainly.

    Steam that once started a game keeps that in its command ("-applaunch 730"), so on
    2026-12-30 each display crash started CS2 again (kuhy: "cs2 starts on its own").
    Its window belongs to steamwebhelper, which does nothing when started alone."""
    def name(w: dict) -> str:
        return os.path.basename((w.get("cmdline") or [""])[0])

    steams = [w for w in windows if name(w) in ("steam", "steamwebhelper")]
    keep = next((w for w in steams if w["kind"] == "app"), steams[0] if steams else None)
    out = []
    for w in windows:
        if w is keep:
            quiet = [] if w["kind"] == "app" else ["-silent"]
            out.append({**w, "cmdline": ["/usr/bin/steam", *quiet], "cwd": None})
        elif w not in steams and "/steamapps/common/" not in (w.get("cmdline") or [""])[0].replace("\\", "/"):
            out.append(w)
    return out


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


def tab_command(tab: dict, shell: str, note: str = CONTINUE) -> str:
    cd = f"cd {shlex.quote(tab['cwd'])} 2>/dev/null"
    if tab.get("tmux"):
        at = tab["tmux"]
        # "=name:" is the exact session (tmux 3.8 takes a bare "=name" for a window).
        # Always in quotes (shlex.quote leaves "=" bare): zsh reads a bare "=name" as the path of a
        # command, fails, and drops the rest of the line, so the window closed at once (2026-12-23).
        target = "'=" + at["session"].replace("'", "'\\''") + ":'"
        return (f"{cd}; tmux -S {shlex.quote(at['socket'])} attach-session -t {target}; "
                f"exec {shell} -i")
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
    for w in without_games(snap.get("windows", [])):
        if w["kind"] == "terminator":
            steps.append(Step("terminator", w["workspace"], ["terminator"], wait_class="Terminator",
                              payload=terminator_json(w, shell, note)))
        elif w["kind"] == "app":
            places = [{"title": w.get("title", ""), "workspace": w["workspace"]}, *w.get("others", [])]
            steps.append(Step("app", w["workspace"],
                              tray_cmdline(reopen_cmdline(w["cmdline"]), window=True), cwd=w.get("cwd"),
                              wait_class=w.get("wm_class"),
                              payload={"places": places} if w.get("others") else {}))
        elif w["kind"] == "tray":
            steps.append(Step("tray", None, tray_cmdline(w["cmdline"], window=False), cwd=w.get("cwd"),
                              payload={"was": w["cmdline"]}))
    if snap.get("pyg"):
        steps.append(Step("pyg", None, ["pacman-yay-gui"]))
    return steps


# The workspaces of leetcode-guard's exercise screen (`kHoldWorkspace` and
# `kAsideWorkspace` in its app/lib/hold/hold_plan.dart).
HOLD_WORKSPACES = ("exercise", "held")


def without_hold_workspaces(snap: dict) -> dict:
    """SNAP with the windows of the exercise screen on a plain workspace.

    The screen itself never comes back with a restore, only its lock can start
    it. On 2026-12-27 the tutor came back alone on a workspace "exercise", and
    kuhy took that for a held exercise whose lock was missing."""
    places = [p for w in snap.get("windows", []) for p in (w, *w.get("others", []))]
    used = {str(p["workspace"]).split(":")[0] for p in places if p.get("workspace")}
    free = next(str(n) for n in range(1, len(used) + 2) if str(n) not in used)
    for p in places:
        if p.get("workspace") in HOLD_WORKSPACES:
            p["workspace"] = free
    if snap.get("focused") in HOLD_WORKSPACES:
        snap["focused"] = free
    return snap


def without_dead_tmux(snap: dict, alive: Callable[[str, str], bool], *, rebooted: bool) -> dict:
    """SNAP with the tabs whose tmux session is gone turned into plain ones.

    Same boot: such a tab reopens its Claude conversation. After a reboot
    cc_revive.py brings those sessions back itself, so the tab is a shell."""
    for w in snap.get("windows", []):
        for t in w.get("tabs", []):
            at = t.get("tmux")
            if at and not alive(at["socket"], at["session"]):
                del t["tmux"]
                t["busy"] = False
                if rebooted:
                    t["claude"] = None
    return snap


def background_command(tab: dict, note: str) -> list[str]:
    """tab's Claude session, resumed in the board's tmux with no window (the
    same shape as cc_revive.py `detached`): it goes on while the desktop is closed."""
    line = f"claude --resume {shlex.quote(tab['claude'])} {shlex.quote(note)}"
    run = (f"systemd-run --user --scope --quiet --collect --slice=app.slice -- "
           f"zsh -ic {shlex.quote(line)}")
    at = tab["tmux"]
    return ["tmux", "-S", at["socket"], "new-session", "-d", "-s", at["session"],
            "-x", "200", "-y", "50", "-c", tab["cwd"], "-e", "CC_TMUX_WRAPPED=1", run]
