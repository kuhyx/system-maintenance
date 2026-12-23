"""Which PC runs the one-account services: the rule, with no I/O.

One record in the Realtime Database says who runs them. The main PC has them
by default; the standby PC takes them when the main PC is off, and gives them
back when it returns.
"""

from __future__ import annotations

from dataclasses import dataclass, field
from enum import Enum
from typing import Any

# A holder that was silent this long is off: a crash, a power cut, no internet.
TTL_MS = 10 * 60_000
# The main PC shut down in order. The standby still waits: it may be a reboot.
REBOOT_MS = 5 * 60_000


class Act(Enum):
    """What this PC does now."""

    KEEP = "keep"  # it holds the services: renew the beat
    GIVE = "give"  # it holds them and the main PC asks for them
    TAKE = "take"  # nobody holds them: bring the state over, then start
    ASK = "ask"  # the main PC, while the standby holds them
    WAIT = "wait"  # the other PC holds them


@dataclass(frozen=True)
class Lease:
    """The record. Times are the server's, in ms."""

    active: str = ""
    epoch: int = 0
    beat: int = 0
    released: bool = True
    wanted_by: str = ""
    parts: dict[str, dict[str, Any]] = field(default_factory=dict)

    @classmethod
    def of(cls, raw: object) -> Lease:
        """Read a record; a missing or strange one means nobody holds it."""
        if not isinstance(raw, dict):
            return cls()
        parts = raw.get("parts")
        return cls(
            active=str(raw.get("active") or ""),
            epoch=int(raw.get("epoch") or 0),
            beat=int(raw.get("beat") or 0),
            released=bool(raw.get("released")),
            wanted_by=str(raw.get("wanted_by") or ""),
            parts=dict(parts) if isinstance(parts, dict) else {},
        )


def decide(lease: Lease, me: str, now: int, *, main: bool) -> Act:
    """Say what the PC ``me`` does at the server time ``now``."""
    if lease.active == me and not lease.released:
        return Act.GIVE if not main and lease.wanted_by not in ("", me) else Act.KEEP
    silent = now - lease.beat
    if main:
        free = lease.released or not lease.active or silent >= TTL_MS
        return Act.TAKE if free else Act.ASK
    if lease.wanted_by not in ("", me) and silent < TTL_MS:
        return Act.WAIT  # the main PC is up and about to take it
    if lease.active == me:
        return Act.TAKE  # it slept or restarted, and nobody took over
    return Act.TAKE if silent >= (REBOOT_MS if lease.released else TTL_MS) else Act.WAIT
