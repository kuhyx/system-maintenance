"""Tests for `session-resume close --keep / --forget` (2026-12-23): the night
lockdown only hides the desktop, so its saved copy is for a crash or a reboot."""

from __future__ import annotations

import subprocess
from pathlib import Path

import _session_resume_core as core
import _session_resume_io as io
import session_resume as sr
from test_session_resume_closed import state, tabs_snap  # noqa: F401 (a fixture)


def test_a_parked_desktop_is_saved_but_nothing_in_it_ends(state: Path, monkeypatch) -> None:
    browser = subprocess.Popen(["sleep", "30"])
    app = {"kind": "app", "workspace": "2", "wm_class": "Helium", "cmdline": ["/opt/helium"], "cwd": "/",
           "pid": browser.pid}
    monkeypatch.setattr(io, "take_snapshot", lambda: tabs_snap() | {"windows": [app]})
    try:
        assert sr.main(["close", "--keep"]) == 0
        assert browser.poll() is None and (state / "closed.json").exists()
        assert sr.main(["close", "--forget"]) == 0
        assert not (state / "closed.json").exists()
        sr.save(tabs_snap(i3_pid=3), state / "closed.json")  # of an earlier desktop: still wanted
        assert sr.main(["close", "--forget"]) == 0
        assert (state / "closed.json").exists()
    finally:
        browser.kill()
        browser.wait()


def test_a_parked_desktop_that_crashed_comes_back_as_it_was_last(state: Path, monkeypatch) -> None:
    sr.save(tabs_snap({"cwd": "/p", "claude": "sid", "busy": True}), state / "closed.json")
    sr.save(tabs_snap({"cwd": "/p", "claude": "sid", "busy": False}), state / "snapshot.json")
    monkeypatch.setattr(io, "live_i3", lambda: None)
    assert sr.main(["close"]) == 0
    saved = sr.load(state / "closed.json")
    assert saved["windows"][0]["tabs"][0]["busy"] is False and saved["note"] == core.CLOSED_NOTE
