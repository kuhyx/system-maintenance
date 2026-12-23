#!/usr/bin/env python3
"""Run tutor, signal-bot and todoImplementer on one of two PCs.

kuhy, 2026-12-23: the main PC runs them; when it is off and the laptop is on,
the laptop does. Each of the three has one outside account, so two PCs must
never run them at once. One record in the Realtime Database says who does; the
state goes over encrypted, as files of a private GitHub repo.

    failover.py run      the service (failover.service)
    failover.py status   who runs them, since when, what was copied

`systemctl stop failover` hands them over; a restart of it does not.

~/.config/failover holds: role (main or standby), key (the same on both PCs),
firebase_auth.json (the session).
"""

from __future__ import annotations

import json
import shutil
import signal
import sys
import tempfile
import threading
import time
from dataclasses import dataclass, field, replace
from pathlib import Path

from _failover_lease import TTL_MS, Act, Lease, decide
from _failover_net import LostRaceError, Record, download, offline, seal, unseal, upload
from _failover_parts import PARTS, Part, gather, put_back
from _failover_services import Services, restarting, runtime_dir

TICK_S = 20
HOLD_TICK_S = 60  # the main PC, when it runs them: nobody can take them from it
COPY_S = 15 * 60
COPY_AWAY_S = 60 * 60  # the laptop may pay for its data: about 10 MB a copy
FIRST_COPY_S = 2 * 60
SILENT_S = TTL_MS / 1000 - 120  # stop before the other PC may start
START_S = 180  # a PC that boots next to this one gets time to show itself
TRIES = 10  # then the main PC starts with the state it has


def say(text: str) -> None:
    """Log one line to the journal."""
    print(text, flush=True)


def describe(error: Exception) -> str:
    """Return an error with what the failed command said."""
    said = (getattr(error, "stderr", "") or "").strip()
    return f"{type(error).__name__}: {error} {said}".strip()


@dataclass
class Failover:
    """This PC's side of the hand-over."""

    me: str
    main: bool
    home: Path
    record: Record
    services: Services
    key: Path
    work: Path
    started: float = field(default_factory=time.monotonic)
    last_seen: float = field(default_factory=time.monotonic)
    next_copy: float = 0.0
    failed: int = 0
    signal_off: bool = True  # not known to run: the first step starts it

    # --- what this PC has already put in place ---

    def _placed(self) -> dict[str, str]:
        try:
            return json.loads((self.work / "placed.json").read_text())
        except (OSError, ValueError):
            return {}

    def _place(self, part: str, sha: str) -> None:
        self.work.mkdir(parents=True, exist_ok=True)
        fresh = self.work / "placed.json.new"
        fresh.write_text(json.dumps({**self._placed(), part: sha}))
        fresh.replace(self.work / "placed.json")

    # --- the state, out and in ---

    def copy_out(self, lease: Lease, *, final: bool) -> Lease:
        """Upload each part that changed; return the record with the new copies.

        A part that fails keeps its older copy: the rest still goes over.
        """
        parts = dict(lease.parts)
        for part in PARTS:
            try:
                sha = self._upload(part, (parts.get(part.name) or {}).get("sha"))
            except Exception as error:  # noqa: BLE001
                say(f"could not copy {part.name} out: {describe(error)}")
                continue
            parts[part.name] = {
                "sha": sha,
                "by": self.me,
                "at": self.record.now,
                "final": final,
            }
        return replace(lease, parts=parts)

    def _upload(self, part: Part, known: str | None) -> str:
        with tempfile.TemporaryDirectory(dir=self._stage()) as stage:
            sha = gather(part, self.home, Path(stage) / "in", self.me)
            if known != sha:
                blob = Path(stage) / f"{part.name}-{sha}"
                seal(Path(stage) / "in", blob, self.key)
                upload(blob)
                say(f"copied {part.name} out: {blob.stat().st_size // 1024} KB")
        return sha

    def due(self, lease: Lease) -> list[Part]:
        """Return the parts that the other PC wrote after this one."""
        placed = self._placed()
        entries = {part: lease.parts.get(part.name) or {} for part in PARTS}
        return [
            part
            for part, entry in entries.items()
            if entry.get("sha") not in (None, placed.get(part.name))
            and entry.get("by") != self.me
        ]

    def copy_in(self, lease: Lease) -> None:
        """Put in place what the other PC wrote after this one."""
        for part in self.due(lease):
            entry = lease.parts[part.name]
            sha = entry["sha"]
            with tempfile.TemporaryDirectory(dir=self._stage()) as stage:
                blob, incoming = Path(stage) / "blob", Path(stage) / "in"
                incoming.mkdir()
                download(f"{part.name}-{sha}", blob)
                unseal(blob, incoming, self.key)
                before = self.work / "before"
                put_back(
                    part, incoming, self.home, before, final=bool(entry.get("final"))
                )
            self._place(part.name, sha)
            say(f"copied {part.name} in, from {entry.get('by')}")

    def _stage(self) -> Path:
        stage = self.work / "stage"
        stage.mkdir(parents=True, exist_ok=True)
        return stage

    # --- one step ---

    def tick(self) -> None:
        """Read the record and do what the rule says."""
        lease = self.record.read()
        act = decide(lease, self.me, self.record.now, main=self.main)
        booting = time.monotonic() - self.started < START_S
        if act is Act.TAKE and booting and not self.main:
            act = Act.WAIT
        if act is Act.TAKE:
            if self.due(lease):
                self.services.keep_off()
            say(f"taking the services over (last: {lease.active or 'nobody'})")
            lease = self.record.write(
                replace(
                    lease,
                    active=self.me,
                    epoch=lease.epoch + 1,
                    released=False,
                    wanted_by="",
                )
            )
            act = Act.KEEP
        elif act is Act.KEEP:
            lease = self.record.write(replace(lease, wanted_by=""))
        self.last_seen = time.monotonic()
        if act is Act.KEEP:
            self._hold(lease)
        elif act is Act.GIVE:
            say(f"{lease.wanted_by} is back: handing the services over")
            self.give(lease)
        else:
            self.services.keep_off()
            if act is Act.ASK and lease.wanted_by != self.me:
                say(f"asking {lease.active} for the services")
                self.record.write(replace(lease, wanted_by=self.me), beat=False)

    def _hold(self, lease: Lease) -> None:
        if not self.services.running():
            self._bring_up(lease)
        if self.signal_off:
            self.services.start_signal()
            self.signal_off = False
        if time.monotonic() >= self.next_copy:
            self.next_copy = time.monotonic() + (COPY_S if self.main else COPY_AWAY_S)
            self.record.write(self.copy_out(self.record.read(), final=False))

    def _bring_up(self, lease: Lease) -> None:
        try:
            self.copy_in(lease)
        except Exception as error:
            self.failed += 1
            if not self.main or self.failed < TRIES:
                raise
            say(f"starting with the state of this PC: {describe(error)}")
        self.failed = 0
        self.signal_off = True
        self.services.start()
        self.next_copy = time.monotonic() + FIRST_COPY_S
        say("the services run here")

    def give(self, lease: Lease) -> None:
        """Stop the services, copy their state out, release the record."""
        self.services.stop()
        lease = self.copy_out(lease, final=True)
        self.record.write(replace(lease, released=True))
        say("released")

    def leave(self) -> None:
        """Hand over because this PC goes off."""
        lease = self.record.read()
        if lease.active == self.me and not lease.released:
            self.give(lease)
        else:
            self.services.keep_off()

    def out_of_reach(self, error: Exception) -> None:
        """Stop what the other PC may start by now.

        No network: only signal-cli goes off, the rest does no harm there. An
        answer that is an error (a sign-in that expired) stops nothing on the
        main PC: its services must not hang on this record.
        """
        if time.monotonic() - self.last_seen < SILENT_S or not self.services.running():
            return
        if not self.main:
            say("no contact with the record: stopping the services")
            self.services.stop()
        elif offline(error) and not self.signal_off:
            say("no network: stopping signal-cli until it is back")
            self.services.stop_signal()
            self.signal_off = True

    def loop(self, stop: threading.Event) -> None:
        """Tick until systemd stops the service."""
        shutil.rmtree(self.work / "stage", ignore_errors=True)
        while not stop.is_set():
            try:
                self.tick()
            except LostRaceError:
                stop.wait(1)
                continue
            except Exception as error:  # noqa: BLE001 - the next tick tries again
                say(describe(error))
                self._fallback(error)
            stop.wait(HOLD_TICK_S if self.main and self.services.running() else TICK_S)
        if restarting():
            say("restart: the services keep running")
            return
        self.leave()

    def _fallback(self, error: Exception) -> None:
        self.out_of_reach(error)
        waited = time.monotonic() - self.last_seen > START_S
        if self.main and waited and not offline(error) and not self.services.running():
            say("the record refuses this PC: starting the services without it")
            self.services.start()
            self.services.start_signal()


def build() -> Failover:
    """Return this PC's side, from the files in ~/.config/failover."""
    home = Path.home()
    config = home / ".config/failover"
    role = (config / "role").read_text().strip()
    record = Record(
        home / ".config/crdt-sync/firebase.json", config / "firebase_auth.json"
    )
    marker = runtime_dir() / "failover/active"
    services = Services(marker, home / "src/signal-bot/.env", main=role == "main")
    me = Path("/etc/hostname").read_text().strip()
    work = home / ".local/state/failover"
    return Failover(me, role == "main", home, record, services, config / "key", work)


def status(side: Failover) -> str:
    """Return who runs the services, for a person."""
    lease = side.record.read()
    age = (side.record.now - lease.beat) // 1000
    who = "nobody" if lease.released else lease.active
    lines = [
        f"runs on: {who} (last: {lease.active}, {age} s ago)",
        f"this PC: {side.me}",
    ]
    for name, entry in sorted(lease.parts.items()):
        minutes = (side.record.now - int(entry.get("at") or 0)) // 60_000
        last = ", the last copy" if entry.get("final") else ""
        lines.append(f"  {name}: from {entry.get('by')}, {minutes} min ago{last}")
    return "\n".join(lines)


def main(argv: list[str]) -> int:
    """Run one command."""
    side = build()
    if argv == ["status"]:
        print(status(side))
    elif argv == ["run"]:
        stop = threading.Event()
        signal.signal(signal.SIGTERM, lambda *_: stop.set())
        side.loop(stop)
    else:
        print(__doc__)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
