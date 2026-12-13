"""Tests for the planned-reboot wait: busy sessions must have read the notice (2026-12-13)."""

from __future__ import annotations

import os
from pathlib import Path

import _session_resume_unwarned as un
import session_resume as sr

UNW_SESSIONS = {
    1: {"sessionId": "s1", "name": "cont-auto-a", "kind": "interactive", "status": "busy"},
    2: {"sessionId": "s2", "kind": "interactive", "status": "busy"},
    3: {"sessionId": "s3", "kind": "interactive", "status": "idle"},
    4: {"sessionId": "s4", "kind": "interactive", "status": "busy"},
    5: {"sessionId": "s5", "kind": "interactive", "entrypoint": "sdk-cli", "status": "busy"},
    6: {"sessionId": "s6", "kind": "interactive", "status": "busy"},
}


def test_unwarned_lists_busy_live_sessions_not_told_or_told_too_recently() -> None:
    told = {"s2": 990.0, "s6": 800.0}.get
    left = un.unwarned(UNW_SESSIONS, lambda pid: pid != 4, told, now=1000.0, grace=120)
    assert left == ["cont-auto-a: not told yet", "s2: told 10s ago"]


def test_unwarned_empty_once_all_told_long_enough() -> None:
    left = un.unwarned(UNW_SESSIONS, lambda pid: True, lambda sid: 0.0, now=1000.0, grace=120)
    assert left == []


def test_check_unwarned_reads_the_told_markers(tmp_path: Path, capsys) -> None:
    me = {os.getpid(): dict(UNW_SESSIONS[1])}
    assert un.check_unwarned("n:1", 0, lambda: me, tmp_path) == 3
    assert capsys.readouterr().out == "cont-auto-a: not told yet\n"
    (tmp_path / "n_1").mkdir()
    (tmp_path / "n_1" / "s1").touch()
    assert un.check_unwarned("n:1", 0, lambda: me, tmp_path) == 0
    assert un.check_unwarned("n:1", 3600, lambda: me, tmp_path) == 3


def test_main_unwarned_asks_the_live_sessions(monkeypatch) -> None:
    seen = {}
    monkeypatch.setattr(sr, "check_unwarned", lambda nid, grace, read: seen.update(a=(nid, grace, read)) or 3)
    assert sr.main(["unwarned", "--notice-id", "7", "--grace", "5"]) == 3
    assert seen["a"] == ("7", 5.0, sr.read_sessions)
