"""The desktop closes on purpose (night lockdown, away mode), also while kuhy
uses it (2026-12-23): save it just before, keep Claude at work just after."""

from __future__ import annotations

import os
import signal
import time
from pathlib import Path
from typing import Callable

import _session_resume_io as io
from _session_resume_core import CLOSED_MAX_AGE, CLOSED_NOTE, CLOSED_SNAPSHOT, SNAPSHOT, load, save
from _session_resume_plan import background_command, is_chromium


def uptime_of(pid: int) -> float:
    """Seconds since PID started."""
    stat = Path(f"/proc/{pid}/stat").read_text()
    ticks = int(stat[stat.rindex(")") + 2:].split()[19])
    return time.time() - io.boot_time() - ticks / os.sysconf("SC_CLK_TCK")


def gone(pids: list[int], seconds: float) -> list[int]:
    """Wait up to SECONDS for PIDS to end; those still there."""
    end = time.monotonic() + seconds

    def running(pid: int) -> bool:
        try:
            return bool(Path(f"/proc/{pid}/cmdline").read_bytes())  # a zombie has none
        except OSError:
            return False

    while True:
        left = [p for p in pids if running(p)]
        if not left or time.monotonic() > end:
            return left
        time.sleep(0.2)


def forget(log: Callable[[str], None]) -> int:
    """The desktop never went (it was parked, and is back): drop its saved copy."""
    snap, i3 = load(CLOSED_SNAPSHOT), io.live_i3()
    if snap and i3 and snap.get("i3_pid") == i3[1]:
        CLOSED_SNAPSHOT.unlink(missing_ok=True)
        log("the desktop is back by itself; its saved copy is gone")
    return 0


def close(log: Callable[[str], None], keep: bool = False) -> int:
    """Just before the desktop goes: save it, and end the browsers cleanly.
    KEEP: it is only parked, so end nothing; the file is for a crash or a reboot."""
    i3, pending = io.live_i3(), load(CLOSED_SNAPSHOT)
    extra = {"note": CLOSED_NOTE, "max_age": CLOSED_MAX_AGE}
    if not i3:
        last = load(SNAPSHOT)
        if last and pending and last.get("i3_pid") == pending.get("i3_pid"):
            save(last | extra, CLOSED_SNAPSHOT)
            log("the parked desktop crashed; its last minute is saved")
        else:
            log("no desktop is open; nothing to save")
        return 0
    if pending and pending.get("i3_pid") != i3[1] and uptime_of(i3[1]) < 180:
        log("the last closed desktop is still being reopened; keeping its file")
        return 0
    # The minute-old one first: the caller may stop a hung fresh one at any time.
    last = load(SNAPSHOT)
    if last and last.get("i3_pid") == i3[1]:
        save(last | extra, CLOSED_SNAPSHOT)
    snap = io.take_snapshot()
    if snap is None:
        log("i3 did not answer; the desktop of a minute ago is saved")
        snap = last or {}
    else:
        save(snap | extra, CLOSED_SNAPSHOT)
        log(f"saved {len(snap['windows'])} windows")
    if keep:
        return 0
    # A browser that loses its display "crashed" and may not reopen its tabs.
    browsers = [w["pid"] for w in snap.get("windows", [])
                if w["kind"] == "app" and w.get("pid") and is_chromium(w["cmdline"])]
    for pid in browsers:
        try:
            os.kill(pid, signal.SIGTERM)
        except OSError:
            pass
    left = gone(browsers, 5)
    if left:
        log(f"browsers still running after 5 s: {left}")
    return 0


def background(log: Callable[[str], None]) -> int:
    """Just after: busy Claude sessions whose terminal is gone work on in tmux."""
    snap = load(CLOSED_SNAPSHOT)
    if not snap or io.live_i3():
        log("no closed desktop")
        return 0
    todo = [t for w in snap.get("windows", []) for t in w.get("tabs", [])
            if t.get("claude") and t.get("busy") and not t.get("tmux")]
    if not todo:
        log("no Claude session to move")
        return 0
    ids = {t["claude"] for t in todo}
    left = gone([pid for pid, s in io.read_sessions().items() if s.get("sessionId") in ids], 15)
    alive = {s.get("sessionId") for pid, s in io.read_sessions().items() if pid in left}
    io.run(["systemctl", "--user", "start", "todoimpl-tmux.service"], timeout=15)
    for t in todo:
        if t["claude"] in alive:  # never two Claudes on one conversation
            log(f"Claude session {t['claude']} still runs; left alone")
            continue
        t["tmux"] = {"socket": f"/tmp/tmux-{os.getuid()}/todoimpl", "session": f"ti-s-{t['claude'][:8]}"}
        if io.run(background_command(t, snap.get("note", CLOSED_NOTE)), timeout=15) is None:
            del t["tmux"]
            log(f"could not move Claude session {t['claude']}; the login reopens it")
            continue
        target = f"={t['tmux']['session']}:"
        for opt in (["prefix", "None"], ["prefix2", "None"], ["status", "off"]):
            io.run(["tmux", "-S", t["tmux"]["socket"], "set-option", "-t", target, *opt])
        log(f"Claude session {t['claude']} goes on in {t['tmux']['session']}")
        save(snap, CLOSED_SNAPSHOT)
    return 0
