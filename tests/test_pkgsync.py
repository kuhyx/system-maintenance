"""pkgsync: the readers, the three-way merge and the commands it runs."""

from __future__ import annotations

import fcntl
import json
import threading
from pathlib import Path

import _pkgsync_install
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
    def __init__(
        self,
        fail: set[str] = frozenset(),
        out: dict[str, str] | None = None,
        said: dict[str, tuple[int, str]] | None = None,
    ) -> None:
        self.ran: list[str] = []
        self.fail, self.out, self.said = fail, out or {}, said or {}

    def __call__(self, cmd: list[str]) -> tuple[int, str]:
        line = " ".join(cmd)
        self.ran.append(line)
        if line in self.said:
            return self.said[line]
        return (1, "error: " + line) if line in self.fail else (0, self.out.get(line, ""))


PACMAN = pkgsync.MANAGERS[0]


S = "sudo -n pacman -S --needed --noconfirm "


@pytest.fixture(autouse=True)
def _no_lock(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    # Not the real lock file: it is there each time this PC runs pacman.
    monkeypatch.setattr(_pkgsync_install, "PACMAN_LOCK", tmp_path / "db.lck")


def test_pacman_batch_then_halves_and_dependency_marking() -> None:
    fake = Fake(fail={S + "a bad", S + "bad"}, out={"pacman -Qq": "dep\n"}, said={"pacman -T a bad": (127, "a\nbad\n")})
    report: list[str] = []
    pkgsync.apply(PACMAN, Plan({}, install={"a": "", "bad": "", "dep": ""}), fake, report)
    assert fake.ran == [
        "pacman -Qq",
        "sudo -n pacman -D --asexplicit dep",
        "pacman -T a bad",
        S + "a bad",
        S + "a",
        S + "bad",
    ]
    assert report[0] == "pacman: marked explicit: dep" and report[1] == "pacman: installed a"
    assert report[2].startswith("pacman: install bad: FAILED") and len(report) == 3


class Refuses(Fake):
    """pacman that refuses each transaction with one of `bad` in it (a blocked name, a conflict)."""

    def __init__(self, bad: set[str]) -> None:
        super().__init__()
        self.bad = bad

    def __call__(self, cmd: list[str]) -> tuple[int, str]:
        if cmd[:2] == ["pacman", "-T"]:
            return 127, "\n".join(cmd[2:])
        self.ran.append(" ".join(cmd))
        hit = sorted(self.bad.intersection(cmd))
        return (1, f"error: {hit[0]} is refused") if hit else (0, "")


def test_one_refused_name_in_256_costs_nine_failed_transactions() -> None:
    # Name by name it was 256 transactions (3 s each on the Yoga) after the first.
    fake, report = Refuses({"p100"}), []
    pkgsync.apply(PACMAN, Plan({}, install={f"p{i:03}": "" for i in range(256)}), fake, report)
    tried = [r for r in fake.ran if r.startswith(S)]
    assert len(tried) == 17 and sum("p100" in r.split() for r in tried) == 9
    assert [r for r in report if "FAILED" in r] == ["pacman: install p100: FAILED error: p100 is refused"]
    done = " ".join(r.removeprefix("pacman: installed ") for r in report if "FAILED" not in r).split()
    assert sorted(done) == [f"p{i:03}" for i in range(256) if i != 100]


def test_when_each_transaction_fails_the_halving_stops() -> None:
    # No network, old package lists: halves of 236 names are 471 failed transactions.
    names = [f"p{i:03}" for i in range(236)]
    fake, report = Refuses(set(names)), []
    pkgsync.apply(PACMAN, Plan({}, install=dict.fromkeys(names, "")), fake, report)
    assert len(fake.ran) == 1 + _pkgsync_install.GIVE_UP == 25  # 1: pacman -Qq
    alone = [r for r in report if r.startswith("pacman: install ")]
    why = "24 transactions failed and none worked, so the cause is not one name"
    assert report[-1] == f"pacman: FAILED {why}: {236 - len(alone)} to install wait for the next sync"
    assert alone[0] == "pacman: install p000: FAILED error: p000 is refused" and len(report) == len(alone) + 1


def test_refused_names_at_the_start_of_the_list_do_not_stop_the_rest() -> None:
    # 12 failed transactions before the first that works: the limit is for none that works.
    names = [f"p{i:03}" for i in range(320)]
    fake, report = Refuses(set(names[:3])), []
    pkgsync.apply(PACMAN, Plan({}, install=dict.fromkeys(names, "")), fake, report)
    assert [r.split()[2] for r in report if "FAILED" in r] == ["p000:", "p001:", "p002:"]
    done = " ".join(r.removeprefix("pacman: installed ") for r in report if "FAILED" not in r).split()
    assert sorted(done) == names[3:]


def test_names_the_repos_lack_are_dropped_and_the_rest_is_one_transaction() -> None:
    lacks = "error: target not found: gone1\nerror: target not found: gone2\n"
    fake = Fake(said={"pacman -T a gone1 gone2 z": (127, "a\ngone1\ngone2\nz\n"), S + "a gone1 gone2 z": (1, lacks)})
    report: list[str] = []
    pkgsync.apply(PACMAN, Plan({}, install=dict.fromkeys(["a", "gone1", "gone2", "z"], "")), fake, report)
    assert fake.ran[-2:] == [S + "a gone1 gone2 z", S + "a z"]
    assert report == [
        "pacman: install gone1: FAILED not in the package repos",
        "pacman: install gone2: FAILED not in the package repos",
        "pacman: installed a z",
    ]


def test_a_name_a_package_here_provides_is_left_out() -> None:
    # The Yoga has pacman-git: a transaction that asks for pacman fails as a whole.
    fake = Fake(said={"pacman -T pacman vim": (127, "vim\n")})
    report: list[str] = []
    pkgsync.apply(PACMAN, Plan({}, install={"pacman": "", "vim": ""}), fake, report)
    assert fake.ran[-1] == S + "vim"
    assert report == ["pacman: provided by a package here, left as it is: pacman", "pacman: installed vim"]
    fake = Fake()  # pacman -T ends with 0: nothing is lacking, so no transaction
    pkgsync.apply(PACMAN, Plan({}, install={"pacman": ""}), fake, [])
    assert fake.ran == ["pacman -Qq", "pacman -T pacman"]
    fake = Fake(said={"pacman -T vim": (1, "error: no answer")})  # no answer: ask for them all
    pkgsync.apply(PACMAN, Plan({}, install={"vim": ""}), fake, [])
    assert fake.ran[-1] == S + "vim"


def test_a_name_in_conflict_with_a_build_that_is_here_is_left_out() -> None:
    # What pacman 7.1 said on the Yoga, 2026-12-23: it has seahorse-git (which provides no seahorse).
    both = ":: seahorse-1:47.0.1-7 and seahorse-git-43.0+39+g75a7140d-1 are in conflict"
    said = f"{both}. Remove seahorse-git? [y/N] error: unresolvable package conflicts detected\n\n{both}\n"
    fake = Fake(said={"pacman -T a seahorse z": (127, "a\nseahorse\nz\n"), S + "a seahorse z": (1, said)})
    report: list[str] = []
    pkgsync.apply(PACMAN, Plan({}, install=dict.fromkeys(["a", "seahorse", "z"], "")), fake, report)
    assert fake.ran[-2:] == [S + "a seahorse z", S + "a z"]
    assert report == ["pacman: seahorse: left out, seahorse-git is here and the two are in conflict", "pacman: installed a z"]
    assert not any("FAILED" in line for line in report)  # so the sync ends with 0
    # Two names of the list in conflict with each other, or a conflict of a dependency: not this case.
    assert _pkgsync_install.in_conflict(":: a-1-1 and z-2-1 are in conflict\n:: dep-1-1 and old-1-1 are in conflict", ["a", "z"]) == {}


def test_a_locked_database_starts_no_transaction() -> None:
    # The Yoga, 2026-12-23: a lock from 5 November failed each of 320 installs.
    _pkgsync_install.PACMAN_LOCK.touch()
    fake = Fake()
    report: list[str] = []
    pkgsync.apply(PACMAN, Plan({}, install={"a": "", "b": ""}, remove=["c"]), fake, report)
    assert fake.ran == [] and len(report) == 1
    assert report[0].startswith("pacman: FAILED the package database is locked")
    assert report[0].endswith(": 2 to install and 1 to remove wait for the next sync")
    uv = next(m for m in pkgsync.MANAGERS if m.name == "uv-tool")  # not pacman's: it goes on
    pkgsync.apply(uv, Plan({}, install={"ruff": ""}), fake, report)
    assert fake.ran == ["uv tool install ruff"]


def test_a_lock_that_appears_midway_stops_the_halving() -> None:
    class Locks(Fake):
        def __call__(self, cmd: list[str]) -> tuple[int, str]:
            if cmd[0] == "sudo":
                _pkgsync_install.PACMAN_LOCK.touch()
            return super().__call__(cmd)

    fake = Locks(fail={S + "a b"}, said={"pacman -T a b": (127, "a\nb\n")})
    report: list[str] = []
    pkgsync.apply(PACMAN, Plan({}, install={"a": "", "b": ""}), fake, report)
    assert [r for r in fake.ran if r.startswith(S)] == [S + "a b"]
    assert report[-1].endswith(": 2 to install wait for the next sync") and len(report) == 1


def test_removal_needed_by_another_package_becomes_a_dependency() -> None:
    fake = Fake(fail={"sudo -n pacman -Rns --noconfirm lib"})
    report: list[str] = []
    pkgsync.apply(PACMAN, Plan({}, remove=["lib", "app"]), fake, report)
    assert fake.ran[-2:] == ["sudo -n pacman -D --asdeps lib", "sudo -n pacman -Rns --noconfirm app"]
    assert report == ["pacman: lib: kept as a dependency", "pacman: app: removed"]


def test_one_by_one_managers_use_their_sources(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(pkgsync, "HOME", tmp_path)
    (tmp_path / "src/local").mkdir(parents=True)
    uv = next(m for m in pkgsync.MANAGERS if m.name == "uv-tool")
    fake = Fake()
    pkgsync.apply(uv, Plan({}, install={"ruff": "", "local": "~/src/local"}), fake, [])
    assert fake.ran == ["uv tool install --from " + str(pkgsync.HOME / "src/local") + " local", "uv tool install ruff"]


def test_a_tool_whose_folder_is_not_on_this_pc_is_left_out(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(pkgsync, "HOME", tmp_path)
    fake, report = Fake(), []
    for name, source in (("uv-tool", "~/mcp/x"), ("cargo", "--path ~/mcp/x")):
        manager = next(m for m in pkgsync.MANAGERS if m.name == name)
        pkgsync.apply(manager, Plan({}, install={"x": source, "web": "--git https://h/web"}), fake, report)
    assert [c for c in fake.ran if c.endswith(" x")] == [] and len(fake.ran) == 2
    assert report[-1] == "cargo: x: left out, this PC has no ~/mcp/x"
    assert not any("FAILED" in r for r in report)


def test_flatpak_runs_as_root() -> None:
    fake = Fake()
    flatpak = next(m for m in pkgsync.MANAGERS if m.name == "flatpak")
    pkgsync.apply(flatpak, Plan({}, install={"net.x.App": ""}, remove=["net.y.App"]), fake, [])
    assert fake.ran == [
        "sudo -n flatpak install -y --noninteractive flathub net.x.App",
        "sudo -n flatpak uninstall -y --noninteractive net.y.App",
    ]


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
