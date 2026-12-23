"""``home_tidy.py layout``: the two files that keep a new PC's ``~`` in the layout.

The one-shot migration wrote them on the main PC, and nothing else did. A PC
that run_all.sh set up had neither: Go, Flutter (fvm) and the Android SDK put
their trees in ``~``, and the XDG folders pointed at ``$HOME/``. On the Yoga,
2026-12-23, the Flutter build of run_all.sh itself made ``~/fvm``.

Only what is missing is written. A block that is in ``~/.zshenv`` stays as it
is: the owner may have changed a line of it by hand.
"""

from __future__ import annotations

import re
from typing import TYPE_CHECKING

from _home_tidy_apply import ENV_BEGIN, _write_env, _write_xdg

if TYPE_CHECKING:
    from _home_tidy_manifest import Manifest


def missing(manifest: Manifest) -> list[str]:
    """Name each of the two files that is not as the manifest wants it."""
    out = []
    rc = manifest.home / ".zshenv"
    if ENV_BEGIN not in (rc.read_text(encoding="utf-8") if rc.exists() else ""):
        out.append("~/.zshenv has no home-tidy block")
    conf = manifest.home / ".config" / "user-dirs.dirs"
    text = conf.read_text(encoding="utf-8") if conf.exists() else ""
    for key, value in manifest.xdg.items():
        found = re.search(rf'^XDG_{key}_DIR="(.*)"$', text, re.MULTILINE)
        if not found or found.group(1) != value:
            out.append(f"XDG_{key}_DIR is not {value}")
    return out


def apply(manifest: Manifest) -> list[str]:
    """Write what is missing; return what was missing before."""
    before = missing(manifest)
    if any(line.startswith("~/.zshenv") for line in before):
        _write_env(manifest)
    if any(line.startswith("XDG_") for line in before):
        _write_xdg(manifest)
    return before
