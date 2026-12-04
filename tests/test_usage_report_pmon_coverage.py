"""Coverage for the previously unexercised branches of _usage_report_pmon.py."""

from __future__ import annotations

import datetime as _dt
import os
from typing import TYPE_CHECKING

import _usage_report_pmon as pmon
from _usage_report_types import _Progress

if TYPE_CHECKING:
    from pathlib import Path


def _progress() -> _Progress:
    return _Progress(enabled=False, total_stages=1)


def _row(stamp: str, pid: int, sm: str, mem: str, command: str) -> str:
    """One `nvidia-smi pmon -o DT` data row (11 fixed columns + command)."""
    return f"{stamp} 0 {pid} C {sm} {mem} 0 0 0 0 {command}\n"


def test_normalize_pmon_command_blank_token_is_unknown() -> None:
    assert pmon._normalize_pmon_command([]) == "unknown"
    assert pmon._normalize_pmon_command(["", "  "]) == "unknown"


def test_normalize_pmon_command_punctuation_only_is_unknown() -> None:
    assert pmon._normalize_pmon_command([";"]) == "unknown"


def test_normalize_pmon_command_all_options_keeps_first_option() -> None:
    assert pmon._normalize_pmon_command(["--flag", "--other"]) == "--flag"


def test_normalize_pmon_command_takes_basename() -> None:
    assert pmon._normalize_pmon_command(["/usr/bin/foo;"]) == "foo"


def test_pid_comm_name_reads_live_process() -> None:
    name = pmon._pid_comm_name(os.getpid())
    assert isinstance(name, str)
    assert name


def test_pid_comm_name_missing_process_is_none() -> None:
    assert pmon._pid_comm_name(-1) is None


def test_aggregate_pmon_missing_log_returns_empty(tmp_path: Path) -> None:
    result, samples = pmon.aggregate_pmon(tmp_path / "absent.log", _progress())
    assert result == {}
    assert samples == 0


def test_aggregate_pmon_skips_headers_short_and_bad_pid_rows(
    tmp_path: Path,
) -> None:
    log = tmp_path / "pmon.log"
    log.write_text(
        "# gpu pid type sm mem enc dec jpg ofa command\n"
        "\n"
        "20240101 12:00:00 0 1234 C\n"  # too few fields
        "20240101 12:00:00 0 notapid C 10.0 20.0 0 0 0 0 foo\n"  # bad pid
        + _row("20240101 12:00:00", 5678, "30.0", "40.0", "bar"),
    )
    result, samples = pmon.aggregate_pmon(log, _progress())
    assert samples == 1
    assert list(result) == ["bar"]


def test_aggregate_pmon_skips_rows_before_begin_epoch(tmp_path: Path) -> None:
    log = tmp_path / "pmon.log"
    log.write_text(
        _row("20240101 12:00:00", 1234, "10.0", "20.0", "foo")
        + _row("20240101 13:00:00", 5678, "30.0", "40.0", "bar")
    )
    # Naive local time, matching how pmon timestamps are interpreted.
    begin_epoch = _dt.datetime(2024, 1, 1, 12, 30).astimezone().timestamp()
    result, samples = pmon.aggregate_pmon(log, _progress(), begin_epoch=begin_epoch)
    assert samples == 1
    assert list(result) == ["bar"]


def test_aggregate_pmon_keeps_rows_with_unparseable_timestamp(
    tmp_path: Path,
) -> None:
    log = tmp_path / "pmon.log"
    log.write_text(
        _row("bogus-date 12:00:00", 1234, "10.0", "20.0", "foo")
        + _row("20240101 12:00:00", 5678, "30.0", "40.0", "bar")
    )
    begin_epoch = _dt.datetime(2024, 1, 1, 0, 0).astimezone().timestamp()
    result, samples = pmon.aggregate_pmon(log, _progress(), begin_epoch=begin_epoch)
    # An unparseable stamp cannot be compared, so the row is kept.
    assert samples == 2
    assert set(result) == {"foo", "bar"}


def test_aggregate_pmon_tracks_peaks_and_sums(tmp_path: Path) -> None:
    log = tmp_path / "pmon.log"
    log.write_text(
        _row("20240101 12:00:00", 1234, "10.0", "20.0", "foo")
        + _row("20240101 12:01:00", 1234, "30.0", "40.0", "foo")
        + _row("20240101 12:02:00", 1234, "25.0", "50.0", "foo")
    )
    result, samples = pmon.aggregate_pmon(log, _progress())
    assert samples == 3
    entry = result["foo"]
    assert entry.peak_sm_pct == 30.0
    assert entry.peak_mem_pct == 50.0
    assert entry.sm_pct_sum == 65.0


def test_aggregate_pmon_treats_dash_as_zero(tmp_path: Path) -> None:
    log = tmp_path / "pmon.log"
    log.write_text(_row("20240101 12:00:00", 1234, "-", "-", "foo"))
    result, samples = pmon.aggregate_pmon(log, _progress())
    assert samples == 1
    assert result["foo"].sm_pct_sum == 0.0
    assert result["foo"].mem_pct_sum == 0.0
