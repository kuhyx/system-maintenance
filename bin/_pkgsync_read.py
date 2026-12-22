"""pkgsync's readers: what each package tool says is installed, as {name: source}."""

from __future__ import annotations

import json
import re
import tomllib
from pathlib import Path

HOME = Path.home()
Specs = dict[str, str]  # name -> install source ("" = the name itself)
# What pacman lets a package be called: no space, no colon.
PACKAGE_NAME = re.compile(r"[A-Za-z0-9@_+][A-Za-z0-9@._+-]*")


def lines(text: str) -> list[str]:
    return [s.strip() for s in text.splitlines() if s.strip() and not s.lstrip().startswith("#")]


def read_pacman(out: str) -> Specs:
    """`pacman -Qq...` -> names. pacman's own complaints come in the same text
    (run() joins stderr); a line that is no package name is one of those."""
    return {name: "" for name in lines(out) if PACKAGE_NAME.fullmatch(name)}


def read_flatpak(out: str) -> Specs:
    """`flatpak list --app --columns=application,origin` -> app: origin."""
    found: Specs = {}
    for row in lines(out):
        app, _, origin = row.partition("\t")
        found[app.strip()] = origin.strip()
    return found


def read_pipx(out: str) -> Specs:
    """`pipx list --json` -> package: its source when that is not the name."""
    try:
        venvs = json.loads(out).get("venvs", {})
    except ValueError, AttributeError:
        return {}
    found: Specs = {}
    for name, venv in venvs.items():
        source = str(venv.get("metadata", {}).get("main_package", {}).get("package_or_url") or name)
        found[name] = "" if source == name else source
    return found


def home_path(path: str) -> str:
    return "~/" + str(Path(path).relative_to(HOME)) if Path(path).is_relative_to(HOME) else path


def read_uv_tools(root: Path) -> Specs:
    """uv tools from their receipts: a pinned version syncs as the bare name (latest)."""
    found: Specs = {}
    for receipt in sorted(root.glob("*/uv-receipt.toml")):
        try:
            reqs = tomllib.loads(receipt.read_text()).get("tool", {}).get("requirements", [])
        except OSError, tomllib.TOMLDecodeError:
            continue
        main = next((r for r in reqs if r.get("name") == receipt.parent.name), reqs[0] if reqs else {})
        name = str(main.get("name") or receipt.parent.name)
        if main.get("git"):
            found[name] = "git+" + str(main["git"])
        elif main.get("directory"):
            found[name] = home_path(str(main["directory"]))
        else:
            found[name] = ""
    return found


def read_cargo(out: str) -> Specs:
    """`cargo install --list`: `name vX:` or `name vX (git+URL#sha):`."""
    found: Specs = {}
    for row in out.splitlines():
        if not row or row[0].isspace():
            continue
        words = row.rstrip(":").split()
        source = words[2].strip("()") if len(words) > 2 else ""
        if source.startswith("git+"):
            found[words[0]] = "--git " + source.removeprefix("git+").split("#")[0]
        elif source.startswith("/"):
            found[words[0]] = "--path " + home_path(source)
        else:
            found[words[0]] = ""
    return found
