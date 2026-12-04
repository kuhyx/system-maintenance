"""Coverage for the previously unexercised branches of _usage_report_types.py."""

from __future__ import annotations

import io
import sys
from typing import TYPE_CHECKING

import _usage_report_types as types_mod
from _usage_report_types import GpuAgg, ProcAgg, _Progress

if TYPE_CHECKING:
    import pytest


class _FakeClock:
    """Stand-in for the ``time`` module so progress timing is deterministic."""

    def __init__(self) -> None:
        self.now = 100.0

    def monotonic(self) -> float:
        return self.now


class _TtyStream(io.StringIO):
    """A StringIO that claims to be a terminal, so _Progress draws."""

    def isatty(self) -> bool:
        return True


def _tty(monkeypatch: pytest.MonkeyPatch) -> tuple[_TtyStream, _FakeClock]:
    stream = _TtyStream()
    clock = _FakeClock()
    monkeypatch.setattr(sys, "stderr", stream)
    monkeypatch.setattr(types_mod, "_time", clock)
    return stream, clock


def test_procagg_avg_rss_mb_without_samples_is_zero() -> None:
    assert ProcAgg(name="foo").avg_rss_mb == 0.0


def test_procagg_avg_rss_mb_averages_samples() -> None:
    p = ProcAgg(name="foo", rss_kb_sum=4096, rss_samples=2)
    assert p.avg_rss_mb == 2.0


def test_gpuagg_avg_sm_pct_without_samples_is_zero() -> None:
    assert GpuAgg(name="foo").avg_sm_pct == 0.0


def test_gpuagg_avg_sm_pct_averages_samples() -> None:
    g = GpuAgg(name="foo", sm_pct_sum=30.0, samples=2)
    assert g.avg_sm_pct == 15.0


def test_progress_disabled_writes_nothing(monkeypatch: pytest.MonkeyPatch) -> None:
    stream, _clock = _tty(monkeypatch)
    p = _Progress(enabled=False, total_stages=1)
    p.start_stage("scan")
    p.update(0.5)
    p.finish()
    assert stream.getvalue() == ""


def test_progress_not_a_tty_writes_nothing(monkeypatch: pytest.MonkeyPatch) -> None:
    stream = io.StringIO()  # isatty() is False
    monkeypatch.setattr(sys, "stderr", stream)
    p = _Progress(enabled=True, total_stages=1)
    p.start_stage("scan")
    p.finish()
    assert stream.getvalue() == ""


def test_progress_start_stage_draws_estimating_line(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    stream, _clock = _tty(monkeypatch)
    p = _Progress(enabled=True, total_stages=2)
    p.start_stage("scan")
    out = stream.getvalue()
    assert out.startswith("\r[1/2] ")
    assert "scan" in out
    assert "0.0%" in out
    assert "estimating" in out


def test_progress_update_reports_eta(monkeypatch: pytest.MonkeyPatch) -> None:
    stream, clock = _tty(monkeypatch)
    p = _Progress(enabled=True, total_stages=1)
    p.start_stage("scan")  # stage starts at t=100
    clock.now = 102.0
    p.update(0.25)  # elapsed 2s, eta = 2 * 0.75 / 0.25 = 6s
    out = stream.getvalue()
    assert "25.0%" in out
    assert "~ 6.0s left" in out


def test_progress_update_clamps_fraction(monkeypatch: pytest.MonkeyPatch) -> None:
    stream, clock = _tty(monkeypatch)
    p = _Progress(enabled=True, total_stages=1)
    p.start_stage("scan")
    clock.now = 200.0
    p.update(-0.5)  # clamped to 0.0 -> estimating
    assert "0.0%" in stream.getvalue()
    clock.now = 300.0
    p.update(1.5)  # clamped to 1.0 -> 100.0%
    assert "100.0%" in stream.getvalue()


def test_progress_update_is_debounced(monkeypatch: pytest.MonkeyPatch) -> None:
    stream, clock = _tty(monkeypatch)
    p = _Progress(enabled=True, total_stages=1)
    p.start_stage("scan")  # draws at t=100
    before = stream.getvalue()
    clock.now = 100.05  # within _PROGRESS_MIN_UPDATE_S of the last draw
    p.update(0.5)
    assert stream.getvalue() == before
    p.update(1.0)  # completion is never debounced
    assert stream.getvalue() != before


def test_progress_finish_prints_total_elapsed(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    stream, clock = _tty(monkeypatch)
    p = _Progress(enabled=True, total_stages=1)
    clock.now = 103.0
    p.finish()
    assert stream.getvalue().endswith("done in 3.0s\n")
