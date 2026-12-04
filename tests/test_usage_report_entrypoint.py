"""Coverage for usage_report's ``python usage_report.py`` entry point."""

from __future__ import annotations

import runpy
import sys

import pytest

import usage_report


def test_running_module_as_script_exits_via_main(
    monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    """The ``__main__`` guard calls main() and exits with its status.

    ``--help`` makes argparse print usage and exit 0 before any report work,
    so this exercises the guard without reading any usage logs.
    """
    monkeypatch.setattr(sys, "argv", ["usage_report.py", "--help"])
    with pytest.raises(SystemExit) as excinfo:
        runpy.run_path(usage_report.__file__, run_name="__main__")
    assert excinfo.value.code == 0
    assert "usage" in capsys.readouterr().out.lower()
