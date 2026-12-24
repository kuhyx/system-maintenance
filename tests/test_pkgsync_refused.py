"""pkgsync: an AUR name that could not be built is not built again each hour."""

from __future__ import annotations

import json
from dataclasses import replace
from pathlib import Path

import _pkgsync_install
import _pkgsync_refused
import pkgsync
import pytest

AUR = next(m for m in pkgsync.MANAGERS if m.name == "aur")
START = 1_800_000_000.0


class Pc:
    """A PC whose yay cannot build the names in `broken`."""

    def __init__(self, has: set[str], broken: set[str]) -> None:
        self.has, self.broken = has, broken
        self.builds: list[str] = []

    def __call__(self, cmd: list[str]) -> tuple[int, str]:
        if cmd[:2] == ["pacman", "-T"]:
            return 127, "\n".join(cmd[2:])
        if cmd[0] != "yay":
            return 0, "\n".join(sorted(self.has))
        names = cmd[cmd.index("--answerclean") + 2 :]
        self.builds.append(" ".join(names))
        if self.broken.intersection(names):
            return 1, "==> ERROR: A failure occurred in build()."
        self.has.update(names)
        return 0, ""


class Clock:
    now = START

    def time(self) -> float:
        return self.now


@pytest.fixture
def box(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Path:
    (tmp_path / "proc").mkdir()
    monkeypatch.setattr(_pkgsync_install, "PROC", tmp_path / "proc")
    monkeypatch.setattr(_pkgsync_install, "PACMAN_LOCK", tmp_path / "db.lck")
    monkeypatch.setattr(pkgsync, "STATE_DIR", tmp_path / "state")
    monkeypatch.setattr(pkgsync, "LISTS", tmp_path / "packages")
    monkeypatch.setattr(pkgsync, "MANAGERS", [replace(AUR, binary="sh")])  # a test box may have no yay
    monkeypatch.setattr(pkgsync, "git", lambda *_args: (0, ""))
    (tmp_path / "state").mkdir()
    pkgsync.write_list(tmp_path / "packages/aur.txt", {"good": "", "hail": ""})
    return tmp_path


@pytest.fixture
def clock(monkeypatch: pytest.MonkeyPatch) -> Clock:
    clock = Clock()
    monkeypatch.setattr(pkgsync.time, "time", clock.time)
    monkeypatch.setattr(pkgsync.time, "sleep", lambda _s: None)
    return clock


def test_a_name_that_failed_waits_three_days_and_the_rest_goes_on(box: Path, clock: Clock) -> None:
    pc = Pc(set(), {"hail"})
    assert pkgsync._sync(pc) == 1
    assert pc.builds == ["good hail", "good", "hail"]
    assert json.loads((box / "state/refused.json").read_text()) == {"hail": START}

    clock.now += 3600
    pkgsync.write_list(box / "packages/aur.txt", {"good": "", "hail": "", "new": ""})
    pc.builds.clear()
    assert pkgsync._sync(pc) == 0  # nothing was tried and failed: the unit is not "failed" for days
    assert pc.builds == ["new"]
    report = (box / "state/report.txt").read_text()
    assert "aur: failed before, next try from " in report and report.count("hail") == 1
    assert "hail" in (box / "packages/aur.txt").read_text()  # still on the list of every PC

    clock.now = START + _pkgsync_refused.WAIT
    pc.broken.clear()  # its maintainer repaired it
    pc.builds.clear()
    assert pkgsync._sync(pc) == 0
    assert pc.builds == ["hail"] and json.loads((box / "state/refused.json").read_text()) == {}


def test_a_failure_with_no_network_does_not_count(box: Path, clock: Clock, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(pkgsync, "git", lambda *args: (int(args[0] == "pull"), ""))
    pc = Pc({"good"}, {"hail"})
    assert pkgsync._sync(pc) == 1 and pc.builds == ["hail"]
    clock.now += 3600
    assert pkgsync._sync(pc) == 1 and pc.builds == ["hail", "hail"]


def test_a_file_that_is_not_readable_or_from_the_future_holds_nothing_back(tmp_path: Path) -> None:
    path = tmp_path / "refused.json"
    assert _pkgsync_refused.load(path) == {}
    path.write_text("not json")
    assert _pkgsync_refused.load(path) == {}
    install, report = {"hail": ""}, []
    _pkgsync_refused.hold_back(install, {"hail": START + 9}, START, report)  # the clock was wrong that day
    assert install == {"hail": ""} and report == []
