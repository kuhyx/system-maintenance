"""pkgsync: many pacman or AUR packages in as few transactions as it takes.

Measured on the Yoga 11e, 2026-12-23: 320 names to install, one transaction
for them all failed, and the retry was one transaction of 3 s per name, each
failing the same way. The causes, and what this file does about each:
  - a lock file left by a power cut: no transaction is started (`locked`);
  - 84 names a package there provides (pacman-git provides pacman), which
    pacman would only swap after a yes: they are left out (`unprovided`);
  - a name the repos do not have, or one the PC's own rules refuse: the
    group goes again without it, or as two halves (`install_batch`);
  - a name another build of the same program is in conflict with (the Yoga
    has seahorse-git, the list says seahorse): pacman would only swap the two
    after a yes, so the build that is here stays (`in_conflict`);
  - a cause that is not one name (no network, old package lists): halves
    then cost two failed transactions per name, so it stops at GIVE_UP.

Measured on the main PC, 2026-12-23 13:50: a sync read the PC while yay was
in the middle of an install, and 9 names went on the list of every PC for
an hour. The sync now reads nothing at such a moment (`busy`).
"""

from __future__ import annotations

import re
from collections.abc import Callable
from pathlib import Path

from _pkgsync_read import lines

Run = Callable[[list[str]], tuple[int, str]]

PACMAN_LOCK = Path("/var/lib/pacman/db.lck")
NOT_FOUND = "error: target not found: "
# pacman 7.1: ":: seahorse-1:47.0.1-7 and seahorse-git-43.0+39+g75a7140d-1 are in conflict"
CONFLICT = re.compile(r"^:: (\S+) and (\S+) are in conflict", re.MULTILINE)
# Failed transactions with none that worked. One refused name in 320 is at
# most 9 of them before the first that works; to reach 24 the first 10 names
# of the 320 must all be refused. With no limit, 236 names that all fail are
# 471 failed transactions (name by name it was 237).
GIVE_UP = 24
PROC = Path("/proc")


def busy() -> str:
    """Why this PC's packages are in the middle of a change, or "".
    yay installs what a build needs as explicit packages and marks them as
    dependencies only when pacman's hooks are done (29 s later that day), and
    during an upgrade a package is not there for a moment. A sync that reads
    the PC then puts the first on the list and takes the second off it, for
    every PC. A lock file from before this boot has no owner: it does not
    count here, and `locked` reports it."""
    for comm in PROC.glob("[0-9]*/comm"):
        try:
            if comm.read_text().strip() == "yay":
                return f"yay runs (pid {comm.parent.name})"
        except OSError:  # the process ended
            continue
    try:
        made = PACMAN_LOCK.stat().st_mtime
    except OSError:
        return ""
    try:
        boot = re.search(r"^btime (\d+)$", (PROC / "stat").read_text(), re.MULTILINE)
    except OSError:
        boot = None
    if boot and made < int(boot[1]):
        return ""
    return f"a pacman transaction runs ({PACMAN_LOCK} is there)"


def locked(who: str, waiting: str, report: list[str]) -> bool:
    """pacman's lock file is there, so each transaction would fail on it."""
    if not PACMAN_LOCK.exists():
        return False
    report.append(f"{who}: FAILED the package database is locked ({PACMAN_LOCK}): {waiting} for the next sync")
    return True


def unprovided(who: str, names: list[str], runner: Run, report: list[str]) -> list[str]:
    """`names` less those a package here provides: pacman asks to swap the
    two, --noconfirm answers no, and the whole transaction fails.
    `pacman -T` prints the names nothing here satisfies (exit code 127)."""
    if not names:
        return []
    code, out = runner(["pacman", "-T", *names])
    lacking = set(lines(out)) if code == 127 else set()
    left = [n for n in names if n in lacking]
    if code not in {0, 127} or (code == 127 and not left):
        return names  # no answer about these names: ask for them all
    if len(left) < len(names):
        report.append(f"{who}: provided by a package here, left as it is: {' '.join(n for n in names if n not in lacking)}")
    return left


def in_conflict(out: str, group: list[str]) -> dict[str, str]:
    """{a name of `group`: the package here that is in conflict with it}, from
    what a failed transaction said. Two names of `group` that are in conflict
    with each other are not in it: as two halves, the first of them goes in."""
    found: dict[str, str] = {}
    for pair in CONFLICT.findall(out):
        one, other = (package.rsplit("-", 2)[0] for package in pair)  # name-version-release
        if (one in group) != (other in group):
            found[one if one in group else other] = other if one in group else one
    return found


def install_batch(
    who: str, command: Callable[[list[str]], list[str]], names: list[str], runner: Run, report: list[str]
) -> list[str]:
    """Install `names`: all at once; a group that fails goes again without the
    names pacman does not know and those a package here is in conflict with,
    or else as two halves, down to the one name that is refused. One bad name
    in 256 costs 9 failed transactions, not 256. When each one fails it stops
    at GIVE_UP of them. Returns the names that were refused one by one."""
    refused: list[str] = []
    groups = [names] if names else []
    failed, worked = 0, False
    while groups:
        left = sum(map(len, groups))
        if locked(who, f"{left} to install wait", report):
            return refused
        if failed >= GIVE_UP and not worked:
            why = f"{failed} transactions failed and none worked, so the cause is not one name"
            report.append(f"{who}: FAILED {why}: {left} to install wait for the next sync")
            return refused
        group = groups.pop(0)
        code, out = runner(command(group))
        if code == 0:
            worked = True
            report.append(f"{who}: installed {' '.join(group)}")
            continue
        failed += 1
        said = {line.strip() for line in out.splitlines()}
        unknown = [n for n in group if NOT_FOUND + n in said]
        refused += unknown
        report.extend(f"{who}: install {n}: FAILED not in the package repos" for n in unknown)
        taken = in_conflict(out, group)
        report.extend(f"{who}: {n}: left out, {taken[n]} is here and the two are in conflict" for n in sorted(taken))
        if unknown or taken:
            rest = [n for n in group if n not in unknown and n not in taken]
            groups[:0] = [rest] if rest else []
        elif len(group) == 1:
            refused += group
            report.append(f"{who}: install {group[0]}: FAILED " + out.strip()[-300:])
        else:
            half = len(group) // 2
            groups[:0] = [group[:half], group[half:]]
    return refused
