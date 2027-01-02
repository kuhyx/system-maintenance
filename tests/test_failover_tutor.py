"""The tutor on two PCs: its tunnel, and the rows each PC signs for itself."""

from __future__ import annotations

from pathlib import Path

import _failover_parts as parts
import _failover_services as services
import pytest

TUTOR = parts.PARTS[0]
LIVE = ".local/lib/tutor-live/current"


def _tutor(home: Path, script: str) -> None:
    """Put a stand-in for the tutor's start script under ``home``."""
    (home / ".local/share/tutor").mkdir(parents=True)
    (home / ".local/share/tutor/ledger.json").write_text("signed by " + home.name)
    program = home / LIVE / "scripts/tutor_program.sh"
    program.parent.mkdir(parents=True)
    program.write_text("#!/bin/bash\n" + script)
    program.chmod(0o755)


@pytest.mark.parametrize("has_peer", [True, False])
def test_the_tunnel_and_the_tutor_never_run_together(
    tmp_path, monkeypatch, *, has_peer: bool
) -> None:
    calls: list[tuple[str, ...]] = []
    monkeypatch.setattr(services, "run", lambda *words, **_: calls.append(words[2:]))
    monkeypatch.setattr(services.Services, "_container_up", lambda _: False)
    monkeypatch.setattr(Path, "home", lambda: tmp_path)
    units = tmp_path / ".config/systemd/user"
    units.mkdir(parents=True)
    if has_peer:
        (units / services.PEER).touch()
    side = services.Services(tmp_path / "run/active", tmp_path / ".env", main=False)

    side.start()
    side.stop()

    tunnel = [c for c in calls if services.PEER in c]
    assert tunnel == ([("stop", services.PEER), ("start", services.PEER)] * has_peer)
    if has_peer:
        assert calls[0] == ("stop", services.PEER)
        assert calls[-1] == ("start", services.PEER)
    assert not side.marker.exists()


def test_the_rows_are_signed_again_where_they_arrive(tmp_path) -> None:
    pc, laptop, blob = (tmp_path / name for name in ("pc", "laptop", "blob"))
    _tutor(pc, '[[ "$*" == "signed-state export "* ]] && echo rows >"$3"')
    _tutor(laptop, '[[ $2 == absorb ]] && cp "$3" ~+/taken || echo old >"$3"')

    parts.gather(TUTOR, pc, blob, "pc")
    parts.put_back(TUTOR, blob, laptop, tmp_path / "before", final=True)

    assert (laptop / LIVE / "taken").read_text() == "rows\n"
    assert (laptop / ".local/share/tutor/ledger.json").read_text() == "signed by pc"


def test_a_tutor_that_can_not_sign_does_not_stop_the_hand_over(
    tmp_path, capsys
) -> None:
    pc, bare, blob = (tmp_path / name for name in ("pc", "bare", "blob"))
    _tutor(pc, "echo no key >&2; exit 1")

    parts.gather(TUTOR, pc, blob, "pc")
    parts.put_back(TUTOR, blob, bare, tmp_path / "before", final=True)

    assert "could not export the signed rows: no key" in capsys.readouterr().out
    assert (bare / ".local/share/tutor/ledger.json").read_text() == "signed by pc"
