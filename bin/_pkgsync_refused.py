"""pkgsync: an AUR name this PC could not build waits before its next try.

EliteBook, 2026-12-23: 11 names of the AUR list cannot be built there (a
PKGBUILD that is broken for everyone, a file that is gone, a name the PC's
own rules refuse). Each hourly sync tried them all again, together and then
as halves, and compiled for minutes each time. Now a name that failed is
left out for WAIT seconds; then it gets one more try. The file refused.json in
the state folder holds {name: time of the failed try}. A failure counts only
when the sync reached the network."""

from __future__ import annotations

import json
import time
from pathlib import Path

WAIT = 3 * 24 * 3600

Refused = dict[str, float]


def load(path: Path) -> Refused:
    try:
        data = json.loads(path.read_text())
    except OSError, ValueError:
        return {}
    return {str(n): float(t) for n, t in data.items()} if isinstance(data, dict) else {}


def hold_back(install: dict[str, str], refused: Refused, now: float, report: list[str]) -> None:
    """Take the names whose wait is not over out of `install`."""
    held = sorted(n for n in install if 0 <= now - refused.get(n, -WAIT) < WAIT)
    for name in held:
        del install[name]
    if held:
        first = time.strftime("%Y-%m-%d %H:%M", time.localtime(min(refused[n] for n in held) + WAIT))
        report.append(f"aur: failed before, next try from {first} on: {' '.join(held)}")


def save(path: Path, refused: Refused, failed: list[str], missing: set[str], now: float) -> None:
    """Keep the names that are still `missing`, and give those that `failed` now the time of now."""
    kept = {n: t for n, t in refused.items() if n in missing} | dict.fromkeys(failed, now)
    path.write_text(json.dumps(kept, indent=1, sort_keys=True))
