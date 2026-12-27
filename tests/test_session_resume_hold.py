"""A restore never brings back the workspaces of the exercise screen (2026-12-27).

kuhy rebooted while the tutor was still on the workspace "exercise" of
leetcode-guard's exercise screen. The restore made that workspace again, with
no lock behind it, and it looked like an exercise whose lock did not show.
"""

from __future__ import annotations

import time
from pathlib import Path

import session_resume as sr
from _session_resume_plan import restore_plan, without_hold_workspaces


def app(workspace: str | None, **more) -> dict:
    return {"kind": "app", "workspace": workspace, "wm_class": "tutor", "cmdline": ["/bin/tutor"], **more}


def test_the_tutor_alone_comes_back_on_workspace_1() -> None:
    snap = without_hold_workspaces({"taken": 1000.0, "focused": "exercise", "windows": [app("exercise")]})
    assert snap["focused"] == "1"
    assert [s.workspace for s in restore_plan(snap, now=1001.0, shell="/bin/zsh")] == ["1"]


def test_it_takes_the_lowest_number_no_other_window_has() -> None:
    snap = without_hold_workspaces({"focused": "2: web", "windows": [
        app("1"), app("2: web"), app("exercise"),
        app("4", others=[{"title": "x", "workspace": "held"}, {"title": "y", "workspace": "4"}]),
    ]})
    assert [w["workspace"] for w in snap["windows"]] == ["1", "2: web", "3", "4"]
    assert [o["workspace"] for o in snap["windows"][3]["others"]] == ["3", "4"]
    assert snap["focused"] == "2: web"


def test_a_snapshot_without_the_exercise_screen_stays_as_it_is() -> None:
    windows = [app("3"), {"kind": "tray", "workspace": None, "cmdline": ["/bin/nm"]}, app(None)]
    snap = without_hold_workspaces({"focused": "3", "windows": [dict(w) for w in windows]})
    assert snap == {"focused": "3", "windows": windows}


def test_restore_never_names_the_exercise_workspace_to_i3(tmp_path: Path, monkeypatch) -> None:
    calls: list[list[str]] = []
    started: list[str | None] = []
    monkeypatch.setattr(sr, "STATE", tmp_path)
    monkeypatch.setattr(sr, "live_i3", lambda: ("/sock", 2))
    monkeypatch.setattr(sr, "i3_tree", lambda _sock: {})
    monkeypatch.setattr(sr, "x_env", lambda _pid: {})
    monkeypatch.setattr(sr, "boot_time", lambda: 0.0)
    monkeypatch.setattr(sr.time, "sleep", lambda _s: None)
    monkeypatch.setattr(sr, "run", lambda argv: calls.append(argv))
    monkeypatch.setattr(sr, "run_step", lambda step, *_a: started.append(step.workspace))
    path = tmp_path / "boot.json"
    sr.save({"taken": time.time(), "i3_pid": 1, "focused": "exercise", "windows": [app("exercise")]}, path)
    assert sr.restore(lambda _line: None, path) == 0
    assert started == ["1"]
    assert calls == [["i3-msg", "-s", "/sock", "workspace", "1"]]
