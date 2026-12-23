"""pkgsync: many pacman or AUR packages in as few transactions as it takes.

Measured on the Yoga 11e, 2026-12-23: 320 names to install, one transaction
for them all failed, and the retry was one transaction of 3 s per name, each
failing the same way. The causes, and what this file does about each:
  - a lock file left by a power cut: no transaction is started (`locked`);
  - 84 names a package there provides (pacman-git provides pacman), which
    pacman would only swap after a yes: they are left out (`unprovided`);
  - a name the repos do not have, or one the PC's own rules refuse: the
    group goes again without it, or as two halves (`install_batch`);
  - a cause that is not one name (no network, old package lists): halves
    then cost two failed transactions per name, so it stops at GIVE_UP.
"""

from __future__ import annotations

from collections.abc import Callable
from pathlib import Path

from _pkgsync_read import lines

Run = Callable[[list[str]], tuple[int, str]]

PACMAN_LOCK = Path("/var/lib/pacman/db.lck")
NOT_FOUND = "error: target not found: "
# Failed transactions with none that worked. One refused name in 320 is at
# most 9 of them before the first that works; to reach 24 the first 10 names
# of the 320 must all be refused. With no limit, 236 names that all fail are
# 471 failed transactions (name by name it was 237).
GIVE_UP = 24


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


def install_batch(
    who: str, command: Callable[[list[str]], list[str]], names: list[str], runner: Run, report: list[str]
) -> None:
    """Install `names`: all at once; a group that fails goes again without the
    names pacman does not know, or else as two halves, down to the one name
    that is refused. One bad name in 256 costs 9 failed transactions, not 256.
    When each one fails it stops at GIVE_UP of them."""
    groups = [names] if names else []
    failed, worked = 0, False
    while groups:
        left = sum(map(len, groups))
        if locked(who, f"{left} to install wait", report):
            return
        if failed >= GIVE_UP and not worked:
            why = f"{failed} transactions failed and none worked, so the cause is not one name"
            report.append(f"{who}: FAILED {why}: {left} to install wait for the next sync")
            return
        group = groups.pop(0)
        code, out = runner(command(group))
        if code == 0:
            worked = True
            report.append(f"{who}: installed {' '.join(group)}")
            continue
        failed += 1
        said = {line.strip() for line in out.splitlines()}
        unknown = [n for n in group if NOT_FOUND + n in said]
        report.extend(f"{who}: install {n}: FAILED not in the package repos" for n in unknown)
        if unknown:
            rest = [n for n in group if n not in unknown]
            groups[:0] = [rest] if rest else []
        elif len(group) == 1:
            report.append(f"{who}: install {group[0]}: FAILED " + out.strip()[-300:])
        else:
            half = len(group) // 2
            groups[:0] = [group[:half], group[half:]]
