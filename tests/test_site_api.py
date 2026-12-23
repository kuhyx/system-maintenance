"""The browser version's bridge (site/web_api.py) to home-tidy and pkgsync."""

from __future__ import annotations

import base64
import io
import json
import re
import shutil
import subprocess
import sys
import time
import tomllib
import zipfile
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO / "site"))

import web_api

UNITS = {
    p.name: p.read_text(encoding="utf-8")
    for p in [*(REPO / "systemd").glob("*.[st]*"), REPO / "bin/auto-system-update.sh"]
    if p.is_file()
}


@pytest.fixture(name="now")
def _now() -> float:
    return time.time()


def test_sample_is_swept_as_the_real_tool_would(now: float) -> None:
    result = web_api.tidy(web_api.sample_listing(now), {}, now)
    moved = {m["src"]: m["dst"] for m in result["moves"]}
    assert moved["~/todo.txt"].startswith("~/inbox/")
    assert "~/draft.md" not in moved
    assert "~/vm-images" not in moved
    assert any("vm-images" in line for line in result["skipped"])
    assert result["bad"] == 0
    assert "/tmp/" not in json.dumps(result)


def test_dates_stick_without_utime_on_symlinks(
    monkeypatch: pytest.MonkeyPatch, now: float
) -> None:
    real = web_api.os.utime

    def pyodide_utime(
        path: Path, times: tuple[float, float], *, follow_symlinks: bool = True
    ) -> None:
        if not follow_symlinks:
            raise NotImplementedError
        real(path, times)

    monkeypatch.setattr(web_api.os, "utime", pyodide_utime)
    result = web_api.tidy(web_api.sample_listing(now), {}, now)
    assert any(m["src"] == "~/todo.txt" for m in result["moves"])


def test_bare_names_and_bad_lines(now: float) -> None:
    entries, bad = web_api.parse_listing("notes/\na.txt\n../escape\n", now)
    assert entries["notes"][0] == "d"
    assert entries["a.txt"][0] == "f"
    assert bad == 1


def test_first_sync_only_installs() -> None:
    result = web_api.packages("pacman", "git 1.0\nhtop 3\n", "git\nfd\n", "", None)
    assert result["install"] == ["fd"]
    assert result["remove"] == []
    assert any("fd" in command for command in result["commands"])


def test_later_sync_drops_and_adds() -> None:
    last = {"local": ["git", "vim"], "listed": ["git", "vim"]}
    result = web_api.packages("pacman", "git\nhtop\n", "git\nvim\n", "", last)
    assert result["added"] == ["htop"]
    assert result["dropped"] == ["vim"]


@pytest.mark.parametrize(
    ("manager", "installed"),
    [
        ("flatpak", "org.videolan.VLC\tflathub"),
        ("pipx", '{"venvs": {}}'),
        ("cargo", "bat v0.24.0:\n    bat"),
    ],
)
def test_other_managers_plan(manager: str, installed: str) -> None:
    result = web_api.packages(manager, installed, "extra flathub\n", "", None)
    assert result["install"] == ["extra"]
    assert result["commands"]


def test_bundle_holds_only_what_was_chosen() -> None:
    options = {
        "chosen": ["home-tidy", "auto-system-update"],
        "user": "alex",
        "lists": {"pacman": "git\n"},
    }
    data = base64.b64decode(web_api.bundle(options, UNITS))
    with zipfile.ZipFile(io.BytesIO(data)) as z:
        names = set(z.namelist())
        assert "systemd/pkgsync.timer" not in names
        assert {"home-tidy.toml", "packages/pacman.txt", "INSTALL.txt"} <= names
        service = z.read("systemd/home-tidy.service").decode()
        assert "__REPO__" not in service
        assert 'ACTUAL_USER="alex"' in z.read("bin/auto-system-update.sh").decode()
        tomllib.loads(z.read("home-tidy.toml").decode())


def test_call_speaks_json() -> None:
    assert "inbox" in json.loads(web_api.call("toml", '[{"allow": "src"}]'))


def test_unreadable_pipx_output_is_refused() -> None:
    with pytest.raises(ValueError, match="pipx list --json"):
        web_api.packages("pipx", "httpie 3.2", "httpie\n", "", None)


def test_the_built_page_holds_each_file_its_python_imports(tmp_path: Path) -> None:
    # pkgsync.py got a new file to import (_pkgsync_install): the page must get it too.
    for part in ("bin", "site", "scripts", "systemd"):
        shutil.copytree(REPO / part, tmp_path / part, ignore=shutil.ignore_patterns("__pycache__"))
    subprocess.run(["bash", str(tmp_path / "scripts/build_site_app.sh")], check=True)
    built = tmp_path / "build/site/py"
    listed = re.search(r"PY_FILES = \[(.*?)\]", (REPO / "site/app.js").read_text(encoding="utf-8"), re.DOTALL)
    assert listed, "site/app.js names the Python files it loads"
    assert set(re.findall(r"'(\w+)'", listed[1])) == {p.stem for p in built.glob("*.py")}
    # As in the browser: only the standard library and the built folder.
    load = "import sys; sys.path.insert(0, sys.argv[1]); import web_api"
    done = subprocess.run([sys.executable, "-I", "-S", "-c", load, str(built)], capture_output=True, text=True, check=False)
    assert done.returncode == 0, done.stderr[-400:]
