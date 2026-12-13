"""Which busy Claude sessions have not read the planned-reboot notice yet.

planned-reboot.sh asks `session-resume unwarned` (as the user) until the
answer is empty, then stops the sessions and reboots. The notice gate
(~/.claude/scripts/cc_reboot_notice.py) touches
~/.claude/cache/reboot-notice-told/<notice id>/<session id> when it shows a
session the notice; that file's mtime is when the session was told.
"""

from __future__ import annotations

import re
import time
from pathlib import Path
from typing import Callable

TOLD_DIR = Path.home() / ".claude/cache/reboot-notice-told"


def told_key(s: object) -> str:
    """File name the reboot notice gate (cc_reboot_notice.py) uses for an id."""
    return re.sub(r"[^A-Za-z0-9_.-]", "_", str(s))


def unwarned(sessions: dict[int, dict], alive: Callable[[int], bool],
             told: Callable[[str], float | None], *, now: float, grace: float) -> list[str]:
    """Busy live Claude sessions not yet told of the reboot, or told < GRACE s ago.

    2026-12-13: a planned reboot was 60 s from stopping a session that was
    inside one long command and had not seen the notice yet. An idle session
    (waiting for kuhy) is at rest and is resumed as it was.
    """
    out: list[str] = []
    for pid, s in sorted(sessions.items()):
        if s.get("kind") != "interactive" or s.get("entrypoint") == "sdk-cli":
            continue
        if s.get("status") != "busy" or not alive(pid):
            continue
        who = s.get("name") or s.get("sessionId") or str(pid)
        at = told(str(s.get("sessionId") or "none"))
        if at is None:
            out.append(f"{who}: not told yet")
        elif now - at < grace:
            out.append(f"{who}: told {now - at:.0f}s ago")
    return out


def check_unwarned(notice_id: str, grace: float, read_sessions: Callable[[], dict[int, dict]],
                   told_dir: Path | None = None, now: float | None = None) -> int:
    """Print the sessions planned-reboot still waits for; 3 while any is left, else 0."""
    base = (told_dir or TOLD_DIR) / told_key(notice_id)

    def told(sid: str) -> float | None:
        try:
            return (base / told_key(sid)).stat().st_mtime
        except OSError:
            return None

    left = unwarned(read_sessions(), lambda pid: Path(f"/proc/{pid}").exists(), told,
                    now=time.time() if now is None else now, grace=grace)
    for line in left:
        print(line)
    return 3 if left else 0
