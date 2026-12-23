"""Who runs the one-account services."""

from __future__ import annotations

import pytest
from _failover_lease import REBOOT_MS, TTL_MS, Act, Lease, decide

NOW = 10_000_000


@pytest.mark.parametrize(
    ("active", "released", "wanted", "silent", "on_main", "on_standby"),
    [
        ("pc", False, "", 0, Act.KEEP, Act.WAIT),
        ("pc", False, "", TTL_MS, Act.KEEP, Act.TAKE),
        ("pc", True, "", 1000, Act.TAKE, Act.WAIT),
        ("pc", True, "", REBOOT_MS, Act.TAKE, Act.TAKE),
        ("laptop", False, "", 0, Act.ASK, Act.KEEP),
        ("laptop", False, "pc", 0, Act.ASK, Act.GIVE),
        ("laptop", True, "pc", REBOOT_MS, Act.TAKE, Act.WAIT),
        ("laptop", False, "", TTL_MS, Act.TAKE, Act.KEEP),
        ("laptop", True, "", 1000, Act.TAKE, Act.TAKE),
    ],
)
def test_decide(active, released, wanted, silent, on_main, on_standby) -> None:
    lease = Lease(active=active, beat=NOW - silent, released=released, wanted_by=wanted)
    assert decide(lease, "pc", NOW, main=True) is on_main
    assert decide(lease, "laptop", NOW, main=False) is on_standby


def test_no_record_goes_to_the_main_pc() -> None:
    assert decide(Lease.of(None), "pc", NOW, main=True) is Act.TAKE
