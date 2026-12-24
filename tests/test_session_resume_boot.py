"""Tests for `session-resume restore --boot`: a boot nobody planned (2026-12-07).

kuhy typed "pc got shut down, continue" into ~22 sessions: power cuts,
crashes and curfew shutdowns had no restore, only GPU faults and planned
reboots did. At login, once per boot, the snapshot taken before the boot is
reopened and busy Claude sessions are told the PC restarted.
"""

from __future__ import annotations

from pathlib import Path

import session_resume as sr
from _session_resume_plan import restore_plan


def busy_snap(busy: bool) -> dict:
    return {"taken": 1000.0, "windows": [{"kind": "terminator", "workspace": "1", "tabs": [
        {"cwd": "/p", "claude": "sid", "busy": busy},
        {"cwd": "/q", "claude": "other", "busy": False}]}]}


def boot_env(tmp_path: Path, monkeypatch, *, booted: float = 5000.0) -> dict:
    monkeypatch.setattr(sr, "STATE", tmp_path)
    monkeypatch.setattr(sr, "SNAPSHOT", tmp_path / "snapshot.json")
    monkeypatch.setattr(sr, "BOOT_SNAPSHOT", tmp_path / "boot.json")
    monkeypatch.setattr(sr, "PLANNED_PENDING", tmp_path / "reboot-pending")
    monkeypatch.setattr(sr, "CLOSED_SNAPSHOT", tmp_path / "closed.json")  # not the real one of this PC
    monkeypatch.setattr(sr, "boot_time", lambda: booted)
    monkeypatch.setattr(sr, "boot_id", lambda: "b1")
    seen: dict = {}
    monkeypatch.setattr(sr, "restore", lambda log, path: seen.setdefault("snap", sr.load(path)) and 0)
    return seen


def test_boot_skip_reasons() -> None:
    s = busy_snap(True)
    assert sr.boot_skip(s, boot_time=2000.0, planned=False) is None
    assert sr.boot_skip(s, boot_time=2000.0, planned=True)
    assert sr.boot_skip(None, boot_time=2000.0, planned=False)
    assert sr.boot_skip(s, boot_time=900.0, planned=False)  # taken since the boot: GPU fault
    assert sr.boot_skip(s, boot_time=1000.0 + 25 * 3600, planned=False)


def test_boot_restore_reopens_the_pre_boot_snapshot_with_the_boot_note(tmp_path: Path, monkeypatch) -> None:
    seen = boot_env(tmp_path, monkeypatch)
    sr.save(busy_snap(True), tmp_path / "snapshot.json")
    assert sr.main(["restore", "--boot"]) == 0
    assert seen["snap"]["note"] == sr.BOOT_NOTE and seen["snap"]["max_age"] == sr.BOOT_MAX_AGE
    assert not (tmp_path / "snapshot.json").exists()  # claimed: the new loop can't overwrite it
    plan = restore_plan(seen["snap"], now=5000.0, shell="/bin/zsh")
    assert "not planned" in plan[0].payload["layout"]["1 p"][0]["command"]


def test_boot_restore_runs_once_per_boot(tmp_path: Path, monkeypatch) -> None:
    seen = boot_env(tmp_path, monkeypatch)
    sr.save(busy_snap(True), tmp_path / "snapshot.json")
    assert sr.main(["restore", "--boot"]) == 0
    seen.clear()
    sr.save(busy_snap(True), tmp_path / "snapshot.json")  # a later login, same boot
    assert sr.main(["restore", "--boot"]) == 0
    assert seen == {}


def test_boot_restore_leaves_a_planned_reboot_alone(tmp_path: Path, monkeypatch) -> None:
    seen = boot_env(tmp_path, monkeypatch)
    sr.save(busy_snap(True), tmp_path / "snapshot.json")
    sr.save(busy_snap(True), tmp_path / "reboot.json")  # planned-reboot.sh restores this one
    assert sr.main(["restore", "--boot"]) == 0
    assert seen == {}
    assert (tmp_path / "boot.skipped.json").exists() and (tmp_path / "reboot.json").exists()


def test_boot_restore_ignores_a_snapshot_from_this_boot(tmp_path: Path, monkeypatch) -> None:
    seen = boot_env(tmp_path, monkeypatch, booted=500.0)  # snapshot taken at 1000, after it
    sr.save(busy_snap(True), tmp_path / "snapshot.json")
    assert sr.main(["restore", "--boot"]) == 0
    assert seen == {} and (tmp_path / "snapshot.json").exists()


def test_snapshot_loop_claims_a_pre_boot_snapshot_before_overwriting(tmp_path: Path, monkeypatch) -> None:
    boot_env(tmp_path, monkeypatch)
    sr.save(busy_snap(True), tmp_path / "snapshot.json")
    monkeypatch.setattr(sr, "take_snapshot", lambda: busy_snap(False) | {"taken": 6000.0})
    assert sr.main(["snapshot", "--out", str(tmp_path / "snapshot.json")]) == 0
    assert sr.load(tmp_path / "boot.json")["taken"] == 1000.0
    assert sr.load(tmp_path / "snapshot.json")["taken"] == 6000.0


def test_boot_restore_sees_a_planned_restore_done_this_boot(tmp_path: Path, monkeypatch) -> None:
    # The planned restore renames reboot.json when it is done: the rename keeps
    # the mtime from before the boot, so only the ctime tells it is from this boot.
    seen = boot_env(tmp_path, monkeypatch)
    sr.save(busy_snap(True), tmp_path / "snapshot.json")
    done = tmp_path / "reboot.restored.json"
    sr.save(busy_snap(True), done)
    import os
    os.utime(done, (100.0, 100.0))  # mtime before the boot, ctime now
    monkeypatch.setattr(sr, "boot_time", lambda: done.stat().st_ctime - 1)
    assert sr.main(["restore", "--boot"]) == 0
    assert seen == {}
