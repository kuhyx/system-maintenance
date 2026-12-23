"""Two PCs hand the one-account services over, with a record in memory."""

from __future__ import annotations

import json
import shutil
import sqlite3
import subprocess
from dataclasses import replace
from pathlib import Path

import _failover_parts as parts
import failover
import pytest
from _failover_lease import REBOOT_MS, TTL_MS, Lease
from _failover_net import LostRaceError, seal, unseal


class Cloud:
    """The record and the uploaded files."""

    def __init__(self, folder: Path) -> None:
        self.lease, self.now, self.folder = Lease(), 10_000_000, folder


class FakeRecord:
    """One PC's view: a write on an old read loses."""

    def __init__(self, cloud: Cloud) -> None:
        self.cloud, self.now, self.seen, self.down = cloud, 0, Lease(), None

    def read(self) -> Lease:
        if self.down:
            raise self.down
        self.now, self.seen = self.cloud.now, self.cloud.lease
        return self.seen

    def write(self, lease: Lease, *, beat: bool = True) -> Lease:
        if self.seen is not self.cloud.lease:
            raise LostRaceError
        self.cloud.lease = replace(lease, beat=self.cloud.now) if beat else lease
        return self.read()


class FakeServices:
    """Remembers what runs."""

    def __init__(self) -> None:
        self.on = self.signal = False
        self.stops = 0

    def running(self) -> bool:
        return self.on

    def start(self) -> None:
        self.on = True

    def start_signal(self) -> None:
        self.signal = True

    def stop_signal(self) -> None:
        self.signal = False

    def stop(self) -> None:
        self.on = self.signal = False
        self.stops += 1

    def keep_off(self) -> None:
        if self.on:
            self.stop()


@pytest.fixture
def pair(tmp_path, monkeypatch):
    cloud = Cloud(tmp_path / "cloud")
    cloud.folder.mkdir()
    monkeypatch.setattr(
        failover, "upload", lambda blob: shutil.copy2(blob, cloud.folder)
    )
    monkeypatch.setattr(
        failover, "download", lambda name, blob: shutil.copy2(cloud.folder / name, blob)
    )
    monkeypatch.setattr(failover, "START_S", -1)
    monkeypatch.setattr(failover, "PARTS", parts.PARTS[:1])
    key = tmp_path / "key"
    key.write_text("k" * 64)

    def pc(name: str, *, main: bool) -> failover.Failover:
        home = tmp_path / name
        (home / ".local/share/tutor").mkdir(parents=True)
        (home / ".local/share/tutor/device_id").write_text(name)
        return failover.Failover(
            name, main, home, FakeRecord(cloud), FakeServices(), key, home / "work"
        )

    return cloud, pc("pc", main=True), pc("laptop", main=False)


def ledger(side: failover.Failover) -> Path:
    return side.home / ".local/share/tutor/ledger.json"


def test_hand_over_and_back(pair) -> None:
    cloud, pc, laptop = pair
    ledger(pc).write_text("one")
    pc.tick()
    laptop.tick()
    assert (pc.services.on, pc.services.signal, laptop.services.on) == (
        True,
        True,
        False,
    )

    pc.leave()
    assert not pc.services.on
    laptop.tick()
    assert not laptop.services.on  # it may be a reboot
    cloud.now += REBOOT_MS
    laptop.tick()
    assert laptop.services.on
    assert ledger(laptop).read_text() == "one"
    assert (laptop.home / ".local/share/tutor/device_id").read_text() == "laptop"

    ledger(laptop).write_text("two")
    pc.tick()  # asks
    assert not pc.services.on
    laptop.tick()  # gives
    assert not laptop.services.on
    laptop.tick()
    assert not laptop.services.on
    pc.tick()  # takes
    assert pc.services.on
    assert ledger(pc).read_text() == "two"
    assert (pc.home / ".local/share/tutor/device_id").read_text() == "pc"


def test_own_state_is_never_replaced_by_its_older_copy(pair) -> None:
    _, pc, _ = pair
    ledger(pc).write_text("one")
    pc.tick()
    pc.leave()
    ledger(pc).write_text("newer")
    pc.tick()
    assert ledger(pc).read_text() == "newer"


def test_a_main_pc_that_was_cut_off_stops_and_asks(pair) -> None:
    cloud, pc, laptop = pair
    ledger(pc).write_text("one")
    pc.tick()
    pc.next_copy = 0
    pc.tick()
    cloud.now += TTL_MS
    laptop.tick()
    assert laptop.services.on
    pc.tick()
    assert not pc.services.on
    assert cloud.lease.wanted_by == "pc"
    beat = cloud.lease.beat
    cloud.now += 1000
    pc.tick()
    assert cloud.lease.beat == beat


def test_the_first_install_stops_nothing(pair) -> None:
    _, pc, _ = pair
    pc.services.on = True
    pc.tick()
    assert pc.services.stops == 0
    assert pc.services.signal


def test_no_network_stops_only_signal_on_the_main_pc(pair, monkeypatch) -> None:
    _, pc, laptop = pair
    monkeypatch.setattr(failover, "SILENT_S", -1)
    pc.tick()
    pc.out_of_reach(ConnectionError())
    assert (pc.services.on, pc.services.signal) == (True, False)
    laptop.services.on = True
    laptop.out_of_reach(ConnectionError())
    assert not laptop.services.on


def test_a_refused_sign_in_does_not_stop_the_main_pc(pair) -> None:
    _, pc, _ = pair
    pc._fallback(ConnectionError())
    assert not pc.services.on
    pc._fallback(KeyError("refresh_token"))
    assert pc.services.on


def test_unfinished_cards_stay_with_their_pc(tmp_path) -> None:
    here, there = tmp_path / "here", tmp_path / "there"
    for home, name, stage in ((here, "a", "implement"), (here, "b", "shipped")):
        run = home / ".cache/todoImplementer" / name
        run.mkdir(parents=True)
        (run / "state.json").write_text(json.dumps({"stage": stage}))
    board = next(p for p in parts.PARTS if p.name == "todoimpl")

    def move(source: Path, target: Path, me: str) -> None:
        out = tmp_path / f"out-{me}"
        parts.gather(board, source, out, me)
        parts.put_back(board, out, target, target / "before", final=True)

    def state(home: Path, name: str) -> dict:
        return json.loads(
            (home / f".cache/todoImplementer/{name}/state.json").read_text()
        )

    move(here, there, "pc")
    assert state(there, "a")["stage"] == "cancelled"
    assert "pc" in state(there, "a")["error"]
    move(there, here, "laptop")
    assert state(here, "a") == {"stage": "implement"}
    assert state(here, "b") == {"stage": "shipped"}


def test_signal_state(tmp_path) -> None:
    home, other = tmp_path / "home", tmp_path / "other"
    data = home / "services/signal-api/data"
    (data / "1.d").mkdir(parents=True)
    (data / "accounts.json").write_text(json.dumps({"accounts": [{"path": "1"}]}))
    (data / "1").write_text(json.dumps({"aciAccountData": {"serviceId": "me"}}))
    live = sqlite3.connect(data / "1.d/account.db")
    live.execute("pragma journal_mode=wal")
    live.execute("create table session (record)")
    live.execute("create table sender_key_shared (address)")
    live.execute("create table sender_key (address)")
    live.execute("insert into session values (1)")
    live.executemany("insert into sender_key values (?)", [("me",), ("friend",)])
    live.commit()  # still open, and only in the -wal file
    bot = home / "src/signal-bot/signal_bot.sqlite3"
    bot.parent.mkdir(parents=True)
    sqlite3.connect(bot).close()
    part = next(p for p in parts.PARTS if p.name == "signal")

    def rows(final: bool) -> list[int]:
        out = tmp_path / f"out-{final}"
        parts.gather(part, home, out, "pc")
        parts.put_back(part, out, other, tmp_path / "before", final=final)
        base = sqlite3.connect(other / "services/signal-api/data/1.d/account.db")
        return [
            base.execute(f"select count(*) from {t}").fetchone()[0]
            for t in ("session", "sender_key")
        ]

    assert rows(True) == [1, 2]
    assert rows(False) == [0, 1]
    live.close()


def test_seal(tmp_path) -> None:
    folder, out, key = tmp_path / "in", tmp_path / "out", tmp_path / "key"
    folder.mkdir()
    out.mkdir()
    (folder / "secret").write_text("words")
    key.write_text("k" * 64)
    seal(folder, tmp_path / "blob", key)
    assert b"words" not in (tmp_path / "blob").read_bytes()
    unseal(tmp_path / "blob", out, key)
    assert (out / "secret").read_text() == "words"
    key.write_text("x" * 64)
    with pytest.raises(subprocess.CalledProcessError):
        unseal(tmp_path / "blob", out, key)
