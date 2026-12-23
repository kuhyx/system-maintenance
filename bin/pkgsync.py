#!/usr/bin/env python3
"""pkgsync: one package list for every PC, kept in this repo's packages/.

Each package manager has a list, packages/<manager>.txt: one package per line,
`name` or `name <install source>`, `#` comments. packages/host-only.txt holds
glob patterns (drivers, microcode, kernels) that never sync.

`sync` (the hourly user timer) is a three-way merge per manager. The state file
remembers what this PC had and what the list said at the last sync, so:
  - a package installed or removed here since then is added to / dropped from
    the list, which is committed and pushed;
  - after `git pull`, a package another PC dropped from the list is removed
    here, and every listed package this PC lacks is installed.
A PC's first sync removes nothing; its extra packages are only reported.

  pkgsync.py save   write the lists from this PC (no git)
  pkgsync.py diff   what this PC lacks and has extra, per list
  pkgsync.py sync   the merge above
"""

from __future__ import annotations

import argparse
import fcntl
import fnmatch
import json
import os
import shutil
import socket
import subprocess
import sys
import time
from collections.abc import Callable
from dataclasses import dataclass, field
from pathlib import Path

# bin/ is on sys.path when this runs as a script, as for the other tools here.
import _pkgsync_refused
from _pkgsync_install import Run, busy, install_batch, locked, unprovided
from _pkgsync_read import (
    Specs,
    lines,
    read_cargo,
    read_flatpak,
    read_pacman,
    read_pipx,
    read_uv_tools,
)

REPO = Path(__file__).resolve().parent.parent
LISTS = REPO / "packages"
HOME = Path.home()
STATE_DIR = Path(os.environ.get("XDG_STATE_HOME", HOME / ".local/state")) / "pkgsync"
UV_TOOLS = HOME / ".local/share/uv/tools"


def build_jobs() -> int:
    """Jobs of one build: every core, with 2 GB of RAM for each job."""
    ram_gb = os.sysconf("SC_PHYS_PAGES") * os.sysconf("SC_PAGE_SIZE") // 2**30
    return max(1, min(os.cpu_count() or 1, ram_gb // 2))


def run(cmd: list[str]) -> tuple[int, str]:
    """(exit code, stdout+stderr) of `cmd`, never reading stdin. makepkg.conf
    leaves MAKEFLAGS unset, so a build that yay starts would use one core."""
    env = {"MAKEFLAGS": f"-j{build_jobs()}", **os.environ}
    try:
        done = subprocess.run(cmd, capture_output=True, text=True, stdin=subprocess.DEVNULL, check=False, env=env)
    except OSError as err:
        return 127, str(err)
    return done.returncode, done.stdout + done.stderr


# ── the managers ─────────────────────────────────────────────────────────────

SUDO_PACMAN = ["sudo", "-n", "pacman"]
# As root: flatpak sets up its folder and the flathub remote only then, and with
# no one at the screen (a new PC, a timer) it refuses a plain user.
SUDO_FLATPAK = ["sudo", "-n", "flatpak"]
NO_ASK = ["--noconfirm"]


def expand(source: str) -> str:
    return str(HOME / source[2:]) if source.startswith("~/") else source


def missing_folder(source: str) -> str:
    """The folder `source` ("~/x" or "--path ~/x") names, when this PC has no such folder."""
    where = source.rpartition(" ")[2]
    return where if where.startswith("~/") and not Path(expand(where)).exists() else ""


@dataclass
class Manager:
    """One list: how to read what is installed, and the install / remove commands."""

    name: str
    binary: str
    read: Callable[[Run], Specs]
    install: Callable[[str, str], list[str]]
    remove: Callable[[str], list[str]]
    batch: bool = False  # pacman-like: one transaction for many names

    def available(self) -> bool:
        return shutil.which(self.binary) is not None


def _uv_install(name: str, source: str) -> list[str]:
    return ["uv", "tool", "install", *(["--from", expand(source)] if source else []), name]


def _cargo_install(name: str, source: str) -> list[str]:
    flag, _, where = source.partition(" ")
    return ["cargo", "install", *([flag, expand(where)] if source else []), name]


MANAGERS = [
    Manager(
        "pacman",
        "pacman",
        lambda r: read_pacman(r(["pacman", "-Qqen"])[1]),
        lambda n, _s: [*SUDO_PACMAN, "-S", "--needed", *NO_ASK, n],
        lambda n: [*SUDO_PACMAN, "-Rns", *NO_ASK, n],
        batch=True,
    ),
    Manager(
        "aur",
        "yay",
        lambda r: read_pacman(r(["pacman", "-Qqem"])[1]),
        lambda n, _s: ["yay", "-S", "--needed", *NO_ASK, "--answerdiff", "None", "--answerclean", "None", n],
        lambda n: [*SUDO_PACMAN, "-Rns", *NO_ASK, n],
        batch=True,
    ),
    Manager(
        "flatpak",
        "flatpak",
        lambda r: read_flatpak(r(["flatpak", "list", "--app", "--columns=application,origin"])[1]),
        lambda n, s: [*SUDO_FLATPAK, "install", "-y", "--noninteractive", s or "flathub", n],
        lambda n: [*SUDO_FLATPAK, "uninstall", "-y", "--noninteractive", n],
    ),
    Manager(
        "pipx",
        "pipx",
        lambda r: read_pipx(r(["pipx", "list", "--json"])[1]),
        lambda n, s: ["pipx", "install", expand(s) if s else n],
        lambda n: ["pipx", "uninstall", n],
    ),
    Manager("uv-tool", "uv", lambda _r: read_uv_tools(UV_TOOLS), _uv_install, lambda n: ["uv", "tool", "uninstall", n]),
    Manager(
        "cargo",
        "cargo",
        lambda r: read_cargo(r(["cargo", "install", "--list"])[1]),
        _cargo_install,
        lambda n: ["cargo", "uninstall", n],
    ),
]


# ── lists, host-only patterns, state ─────────────────────────────────────────


def host_only(root: Path = LISTS) -> list[str]:
    path = root / "host-only.txt"
    return lines(path.read_text()) if path.is_file() else []


def shared(specs: Specs, patterns: list[str]) -> Specs:
    return {n: s for n, s in specs.items() if not any(fnmatch.fnmatchcase(n, p) for p in patterns)}


def load_list(path: Path) -> Specs:
    if not path.is_file():
        return {}
    found: Specs = {}
    for row in lines(path.read_text()):
        name, _, source = row.partition(" ")
        found[name] = source.strip()
    return found


HEADER = "# pkgsync list: one package per line, `name` or `name <source>` (bin/pkgsync.py)\n"


def write_list(path: Path, specs: Specs) -> None:
    body = "".join(f"{n} {s}".rstrip() + "\n" for n, s in sorted(specs.items()))
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(HEADER + body)


def load_state(path: Path) -> dict[str, dict[str, list[str]]]:
    try:
        data = json.loads(path.read_text())
    except OSError, ValueError:
        return {}
    return data if isinstance(data, dict) else {}


# ── the merge ────────────────────────────────────────────────────────────────


@dataclass
class Plan:
    """What one sync does for one manager."""

    listed: Specs  # the list after this PC's own changes
    install: Specs = field(default_factory=dict)
    remove: list[str] = field(default_factory=list)
    added: list[str] = field(default_factory=list)  # this PC's new packages, now listed
    dropped: list[str] = field(default_factory=list)  # this PC's removals, now unlisted


def plan(local: Specs, listed: Specs, last: dict[str, list[str]] | None) -> Plan:
    """Three-way merge of this PC (`local`), the pulled list and the last sync."""
    if last is None:  # first sync here: change nothing on either side but installs
        return Plan(dict(listed), install={n: s for n, s in listed.items() if n not in local})
    had, was_listed = set(last.get("local", [])), set(last.get("listed", []))
    added = sorted(n for n in local if n not in had and n not in listed)
    dropped = sorted(n for n in had if n not in local and n in listed)
    merged = {n: s for n, s in listed.items() if n not in dropped} | {n: local[n] for n in added}
    remove = sorted(n for n in local if n in was_listed and n not in listed and n not in added)
    install = {n: s for n, s in merged.items() if n not in local}
    return Plan(merged, install=install, remove=remove, added=added, dropped=dropped)


# ── doing it ─────────────────────────────────────────────────────────────────


def apply(manager: Manager, p: Plan, runner: Run, report: list[str]) -> list[str]:
    """Do what `p` says. Returns the names a pacman-like manager refused."""
    refused: list[str] = []
    waiting = f"{len(p.install)} to install and {len(p.remove)} to remove wait"
    if manager.batch and (p.install or p.remove) and locked(manager.name, waiting, report):
        return refused
    if manager.batch and p.install:
        names = sorted(p.install)
        if manager.name == "pacman":
            installed = set(lines(runner(["pacman", "-Qq"])[1]))
            deps = [n for n in names if n in installed]
            if deps and runner([*SUDO_PACMAN, "-D", "--asexplicit", *deps])[0] == 0:
                report.append(f"pacman: marked explicit: {' '.join(deps)}")
                names = [n for n in names if n not in installed]
        # One transaction for many names; _pkgsync_install says what it does when that fails.
        names = unprovided(manager.name, names, runner, report)
        refused = install_batch(
            manager.name, lambda group: [*manager.install(group[0], "")[:-1], *group], names, runner, report
        )
    else:
        for name in sorted(p.install):
            if gone := missing_folder(p.install[name]):
                report.append(f"{manager.name}: {name}: left out, this PC has no {gone}")
                continue
            code, out = runner(manager.install(name, p.install[name]))
            report.append(f"{manager.name}: install {name}: " + ("ok" if code == 0 else "FAILED " + out.strip()[-300:]))
    for name in p.remove:
        code, out = runner(manager.remove(name))
        if code != 0 and manager.batch:  # another package needs it: keep it, as a dependency
            code, out = runner([*SUDO_PACMAN, "-D", "--asdeps", name])
            verb = "kept as a dependency" if code == 0 else "remove FAILED " + out.strip()[-300:]
        else:
            verb = "removed" if code == 0 else "remove FAILED " + out.strip()[-300:]
        report.append(f"{manager.name}: {name}: {verb}")
    return refused


def git(*args: str) -> tuple[int, str]:
    return run(["git", "-C", str(REPO), *args])


def push_lists(message: str, report: list[str]) -> None:
    git("add", "--", str(LISTS))
    if git("diff", "--cached", "--quiet", "--", str(LISTS))[0] == 0:
        return
    code, out = git("commit", "-q", "-m", message, "--", str(LISTS))
    if code != 0:
        report.append("git commit FAILED " + out.strip()[-300:])
        return
    for _ in range(2):
        if git("push", "-q")[0] == 0:
            report.append("list pushed: " + message)
            return
        git("pull", "-q", "--rebase", "--autostash")
    report.append("git push FAILED; the next sync retries")


def local_specs(manager: Manager, runner: Run, patterns: list[str]) -> Specs:
    return shared(manager.read(runner), patterns)


def cmd_save(runner: Run) -> int:
    patterns = host_only()
    for m in MANAGERS:
        if m.available():
            write_list(LISTS / f"{m.name}.txt", local_specs(m, runner, patterns))
    return 0


def cmd_diff(runner: Run) -> int:
    patterns = host_only()
    for m in MANAGERS:
        if not m.available():
            continue
        local, listed = local_specs(m, runner, patterns), load_list(LISTS / f"{m.name}.txt")
        missing, extra = sorted(set(listed) - set(local)), sorted(set(local) - set(listed))
        print(f"{m.name}: {len(missing)} missing here, {len(extra)} only here")
        for n in missing:
            print(f"  - {n}")
        for n in extra:
            print(f"  + {n}")
    return 0


def cmd_sync(runner: Run) -> int:
    # One sync at a time: the timer and a sync started by hand (run_all.sh)
    # would run two yay at once. The second one waits for the first.
    STATE_DIR.mkdir(parents=True, exist_ok=True)
    with (STATE_DIR / "lock").open("w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        return _sync(runner)


def _sync(runner: Run) -> int:
    report: list[str] = []
    # Retried once: a fetch running at the same moment (deploy.sh's) can make
    # pull fail with "Cannot rebase onto multiple branches".
    code, out = git("pull", "-q", "--rebase", "--autostash")
    if code != 0:
        time.sleep(30)
        code, out = git("pull", "-q", "--rebase", "--autostash")
    online = code == 0
    if not online:
        report.append("git pull FAILED (syncing the local copy) " + out.strip()[-300:])
    if why := busy():  # right before the first read of this PC
        note = f"pkgsync: skipped, {why}: no list and no package was changed, the next sync tries again\n"
        (STATE_DIR / "report.txt").write_text(note)
        print(note, end="")
        return 1
    state_path = STATE_DIR / "last.json"
    state = load_state(state_path)
    patterns = host_only()
    plans: list[tuple[Manager, Plan]] = []
    changes: list[str] = []
    for m in MANAGERS:
        if not m.available():
            continue
        p = plan(local_specs(m, runner, patterns), load_list(LISTS / f"{m.name}.txt"), state.get(m.name))
        if p.added or p.dropped:
            write_list(LISTS / f"{m.name}.txt", p.listed)
            changes += [f"+{n}" for n in p.added] + [f"-{n}" for n in p.dropped]
        plans.append((m, p))
    if changes:
        push_lists(f"pkgsync {socket.gethostname()}: {' '.join(changes)}", report)
    refused_path = STATE_DIR / "refused.json"
    for m, p in plans:
        refused, now = _pkgsync_refused.load(refused_path) if m.name == "aur" else {}, time.time()
        _pkgsync_refused.hold_back(p.install, refused, now, report)
        failed = apply(m, p, runner, report)
        local = local_specs(m, runner, patterns)
        if m.name == "aur":
            _pkgsync_refused.save(refused_path, refused, failed if online else [], set(p.listed) - set(local), now)
        state[m.name] = {"local": sorted(local), "listed": sorted(p.listed)}
    STATE_DIR.mkdir(parents=True, exist_ok=True)
    state_path.write_text(json.dumps(state, indent=1))
    (STATE_DIR / "report.txt").write_text("".join(f"pkgsync: {r}\n" for r in report))
    print("\n".join(report) or "pkgsync: in sync")
    return 1 if any("FAILED" in r for r in report) else 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("command", choices=["save", "diff", "sync"])
    args = parser.parse_args(argv)
    return {"save": cmd_save, "diff": cmd_diff, "sync": cmd_sync}[args.command](run)


if __name__ == "__main__":
    sys.exit(main())
