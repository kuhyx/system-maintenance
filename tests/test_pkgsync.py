"""pkgsync: the readers, the three-way merge and the commands it runs."""

from __future__ import annotations

import fcntl
import json
import threading
from pathlib import Path

import pkgsync
import pytest
from pkgsync import Plan, plan


def test_first_sync_only_installs_and_keeps_extras() -> None:
    p = plan({"git": "", "extra": ""}, {"git": "", "vim": ""}, None)
    assert p.install == {"vim": ""} and p.remove == [] and p.added == [] and p.listed == {"git": "", "vim": ""}


def test_local_install_and_removal_edit_the_list() -> None:
    last = {"local": ["git", "old"], "listed": ["git", "old"]}
    p = plan({"git": "", "new": "src"}, {"git": "", "old": ""}, last)
    assert p.added == ["new"] and p.dropped == ["old"]
    assert p.listed == {"git": "", "new": "src"} and p.install == {} and p.remove == []


def test_other_pc_changes_install_and_remove_here() -> None:
    last = {"local": ["git", "gone", "mine"], "listed": ["git", "gone"]}
    # Another PC dropped `gone` and added `fresh`; `mine` was never listed, so it stays.
    p = plan({"git": "", "gone": "", "mine": ""}, {"git": "", "fresh": ""}, last)
    assert p.remove == ["gone"] and p.install == {"fresh": ""} and p.added == []


def test_failed_install_is_retried_not_dropped() -> None:
    last = {"local": ["git"], "listed": ["git", "broken"]}
    p = plan({"git": ""}, {"git": "", "broken": ""}, last)
    assert p.install == {"broken": ""} and p.dropped == [] and "broken" in p.listed


def test_readers() -> None:
    assert pkgsync.read_flatpak("net.x.App\tflathub\n") == {"net.x.App": "flathub"}
    venvs = {"venvs": {"a": {"metadata": {"main_package": {"package_or_url": "a"}}},
                       "b": {"metadata": {"main_package": {"package_or_url": "git+https://h/b"}}}}}
    assert pkgsync.read_pipx(json.dumps(venvs)) == {"a": "", "b": "git+https://h/b"}
    assert pkgsync.read_pipx("not json") == {}
    cargo = "apkeep v1.0.0:\n    apkeep\ntool v0.1.0 (https://github.com/x/tool#ab12):\nloc v0.2.0 (/opt/loc):\n"
    assert pkgsync.read_cargo(cargo) == {"apkeep": "", "tool": "", "loc": "--path /opt/loc"}
    assert pkgsync.read_cargo("g v1.0.0 (git+https://h/g#ab):\n") == {"g": "--git https://h/g"}


def test_pacman_complaint_is_not_a_package() -> None:
    # 2026-12-20: a broken local db entry made pacman print this on stderr and
    # it was written into packages/pacman.txt as a package to install.
    out = "dex\nerror: could not open file /var/lib/pacman/local/dex-0.10.1-1/desc: No such file or directory\ngtk3\n"
    assert pkgsync.read_pacman(out) == {"dex": "", "gtk3": ""}
    assert pkgsync.read_pacman("lib32-gcc-libs\nlibsigc++\nr\n7zip\n") == {
        "lib32-gcc-libs": "", "libsigc++": "", "r": "", "7zip": ""}


def test_uv_receipts(tmp_path: Path) -> None:
    for name, req in {
        "ruff": '{ name = "ruff", specifier = "==0.1" }',
        "miio": '{ name = "miio", git = "https://h/miio" }',
        "local": f'{{ name = "local", directory = "{pkgsync.HOME}/src/local" }}',
    }.items():
        (tmp_path / name).mkdir()
        (tmp_path / name / "uv-receipt.toml").write_text(f"[tool]\nrequirements = [{req}]\n")
    assert pkgsync.read_uv_tools(tmp_path) == {"ruff": "", "miio": "git+https://h/miio", "local": "~/src/local"}


def test_lists_round_trip_and_host_only(tmp_path: Path) -> None:
    pkgsync.write_list(tmp_path / "x.txt", {"b": "", "a": "~/src/a"})
    assert (tmp_path / "x.txt").read_text().splitlines()[1:] == ["a ~/src/a", "b"]
    assert pkgsync.load_list(tmp_path / "x.txt") == {"a": "~/src/a", "b": ""}
    (tmp_path / "host-only.txt").write_text("# drivers\nnvidia*\nlinux\n")
    pats = pkgsync.host_only(tmp_path)
    assert pkgsync.shared({"nvidia-utils": "", "linux": "", "linux-api": "", "git": ""}, pats) == {
        "linux-api": "",
        "git": "",
    }


class Fake:
    def __init__(self, fail: set[str] = frozenset(), out: dict[str, str] | None = None) -> None:
        self.ran: list[str] = []
        self.fail, self.out = fail, out or {}

    def __call__(self, cmd: list[str]) -> tuple[int, str]:
        line = " ".join(cmd)
        self.ran.append(line)
        return (1, "error: " + line) if line in self.fail else (0, self.out.get(line, ""))


PACMAN = pkgsync.MANAGERS[0]


def test_pacman_batch_then_one_by_one_and_dependency_marking() -> None:
    fake = Fake(
        fail={"sudo -n pacman -S --needed --noconfirm a bad", "sudo -n pacman -S --needed --noconfirm bad"},
        out={"pacman -Qq": "dep\n"},
    )
    report: list[str] = []
    pkgsync.apply(PACMAN, Plan({}, install={"a": "", "bad": "", "dep": ""}), fake, report)
    assert fake.ran == [
        "pacman -Qq",
        "sudo -n pacman -D --asexplicit dep",
        "sudo -n pacman -S --needed --noconfirm a bad",
        "sudo -n pacman -S --needed --noconfirm a",
        "sudo -n pacman -S --needed --noconfirm bad",
    ]
    assert report[0] == "pacman: marked explicit: dep" and "FAILED" in report[-1]


def test_removal_needed_by_another_package_becomes_a_dependency() -> None:
    fake = Fake(fail={"sudo -n pacman -Rns --noconfirm lib"})
    report: list[str] = []
    pkgsync.apply(PACMAN, Plan({}, remove=["lib", "app"]), fake, report)
    assert fake.ran[-2:] == ["sudo -n pacman -D --asdeps lib", "sudo -n pacman -Rns --noconfirm app"]
    assert report == ["pacman: lib: kept as a dependency", "pacman: app: removed"]


def test_one_by_one_managers_use_their_sources() -> None:
    uv = next(m for m in pkgsync.MANAGERS if m.name == "uv-tool")
    fake = Fake()
    pkgsync.apply(uv, Plan({}, install={"ruff": "", "local": "~/src/local"}), fake, [])
    assert fake.ran == ["uv tool install --from " + str(pkgsync.HOME / "src/local") + " local", "uv tool install ruff"]


def test_a_second_sync_waits_for_the_first(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    ran: list[str] = []
    monkeypatch.setattr(pkgsync, "STATE_DIR", tmp_path)
    monkeypatch.setattr(pkgsync, "_sync", lambda _runner: ran.append("sync") or 0)
    with (tmp_path / "lock").open("w") as held:
        fcntl.flock(held, fcntl.LOCK_EX)
        second = threading.Thread(target=pkgsync.cmd_sync, args=(Fake(),))
        second.start()
        second.join(0.3)
        assert second.is_alive() and ran == []
    second.join(5)
    assert ran == ["sync"]
