"""``home_tidy.py layout``: a new PC gets the env block and the XDG folders."""

from __future__ import annotations

from pathlib import Path

import pytest
from home_tidy_fixture import build_home

import home_tidy


@pytest.fixture
def home(tmp_path: Path) -> Path:
    build_home(tmp_path)
    return tmp_path


def _run(home: Path, *rest: str) -> int:
    return home_tidy.main(["--home", str(home), "--manifest", str(home / "home-tidy.toml"), "--state-dir", str(home / ".state"), "layout", *rest])


def test_a_new_pc_gets_both_files_and_a_second_run_writes_nothing(home: Path, capsys: pytest.CaptureFixture[str]) -> None:
    dirs = home / ".config" / "user-dirs.dirs"
    assert 'XDG_DESKTOP_DIR="$HOME/"' in dirs.read_text(encoding="utf-8")  # the fixture: as on the Yoga
    assert _run(home, "--check") == 1
    assert "missing: ~/.zshenv has no home-tidy block" in capsys.readouterr().out
    assert not (home / ".zshenv").exists()  # --check writes nothing

    assert _run(home) == 0
    assert 'export GOPATH="$HOME/data/go"' in (home / ".zshenv").read_text(encoding="utf-8")
    assert 'XDG_DESKTOP_DIR="$HOME/inbox"' in dirs.read_text(encoding="utf-8")
    assert (home / ".config" / "user-dirs.conf").read_text(encoding="utf-8") == "enabled=False\n"
    assert _run(home, "--check") == 0

    capsys.readouterr()
    assert _run(home) == 0
    assert capsys.readouterr().out == ""


def test_a_block_the_owner_changed_stays_as_it_is(home: Path) -> None:
    mine = '# >>> home-tidy >>>\nexport GOPATH="$HOME/sdk/elsewhere"\n# <<< home-tidy <<<\n'
    (home / ".zshenv").write_text(mine, encoding="utf-8")
    assert _run(home) == 0
    assert (home / ".zshenv").read_text(encoding="utf-8") == mine
    assert _run(home, "--check") == 0


def test_one_folder_that_points_elsewhere_is_seen(home: Path) -> None:
    assert _run(home) == 0
    dirs = home / ".config" / "user-dirs.dirs"
    dirs.write_text(dirs.read_text(encoding="utf-8").replace('"$HOME/Documents"', '"$HOME/"'), encoding="utf-8")
    assert _run(home, "--check") == 1
    assert _run(home) == 0
    assert _run(home, "--check") == 0
