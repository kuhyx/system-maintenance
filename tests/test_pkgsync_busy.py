"""pkgsync reads nothing while yay or a pacman transaction changes the PC."""

from __future__ import annotations

import json
import os
from dataclasses import replace
from pathlib import Path

import _pkgsync_install
import pkgsync
import pytest

BOOT = 1_000_000


class Pc:
    """A PC with one package manager: what it has, and each command it got."""

    def __init__(self, has: str) -> None:
        self.has = has
        self.ran: list[str] = []

    def __call__(self, cmd: list[str]) -> tuple[int, str]:
        self.ran.append(" ".join(cmd))
        return 0, self.has if cmd == ["pacman", "-Qqen"] else ""


@pytest.fixture
def box(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Path:
    """A /proc, a lock path, a state folder and the lists, all in tmp_path."""
    (tmp_path / "proc/1").mkdir(parents=True)
    (tmp_path / "proc/1/comm").write_text("systemd\n")
    (tmp_path / "proc/stat").write_text(f"cpu  1 2 3\nbtime {BOOT}\nprocesses 9\n")
    (tmp_path / "proc/self").mkdir()  # not a process id: never read
    (tmp_path / "proc/self/comm").write_text("yay\n")
    (tmp_path / "proc/77").mkdir()  # a process that ended after it was listed
    (tmp_path / "proc/77/comm").symlink_to(tmp_path / "gone")
    monkeypatch.setattr(_pkgsync_install, "PROC", tmp_path / "proc")
    monkeypatch.setattr(_pkgsync_install, "PACMAN_LOCK", tmp_path / "db.lck")
    monkeypatch.setattr(pkgsync, "STATE_DIR", tmp_path / "state")
    monkeypatch.setattr(pkgsync, "LISTS", tmp_path / "packages")
    # `sh` as its program: a test box may have no pacman, and the list is read all the same.
    monkeypatch.setattr(pkgsync, "MANAGERS", [replace(pkgsync.MANAGERS[0], binary="sh")])
    (tmp_path / "state").mkdir()
    return tmp_path


def test_a_sync_in_the_middle_of_a_yay_install_lists_nothing(box: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    """Main PC, 2026-12-23: yay installed scdoc for a build at 13:49:45, the
    sync read the PC at 13:50:03 and listed it, yay marked it as a dependency
    at 13:50:14. The Yoga installed it from the list; the next sync here took
    it off the list again."""
    git: list[str] = []
    monkeypatch.setattr(pkgsync, "git", lambda *args: (git.append(args[0]), (0, ""))[1])
    pkgsync.write_list(box / "packages/pacman.txt", {"git": ""})
    listed = (box / "packages/pacman.txt").read_text()
    last = json.dumps({"pacman": {"local": ["git"], "listed": ["git"]}})
    (box / "state/last.json").write_text(last)
    (box / "proc/4242").mkdir()
    (box / "proc/4242/comm").write_text("yay\n")

    pc = Pc("git\nscdoc\n")  # scdoc is explicit until yay marks it
    assert pkgsync._sync(pc) == 1
    assert pc.ran == [] and git == ["pull"]
    assert (box / "packages/pacman.txt").read_text() == listed
    assert (box / "state/last.json").read_text() == last
    report = (box / "state/report.txt").read_text()
    assert report.startswith("pkgsync: skipped, yay runs (pid 4242): ") and report.count("\n") == 1

    (box / "proc/4242/comm").unlink()  # yay is done: scdoc is a dependency now
    pc = Pc("git\n")
    assert pkgsync._sync(pc) == 0
    assert pc.ran[0] == "pacman -Qqen" and git == ["pull", "pull"]
    assert (box / "packages/pacman.txt").read_text() == listed
    assert (box / "state/report.txt").read_text() == ""


def test_a_transaction_of_this_boot_is_busy_and_an_old_lock_is_not(box: Path) -> None:
    lock = box / "db.lck"
    assert _pkgsync_install.busy() == ""  # no yay, no lock; pid 77 is gone
    lock.touch()
    os.utime(lock, (BOOT + 5, BOOT + 5))
    assert _pkgsync_install.busy() == f"a pacman transaction runs ({lock} is there)"
    # The Yoga, 2026-12-23: a lock from 5 November, left by a power cut.
    os.utime(lock, (BOOT - 5, BOOT - 5))
    assert _pkgsync_install.busy() == ""
    (box / "proc/stat").unlink()  # the boot time is not known: the lock counts
    assert _pkgsync_install.busy() != ""
