"""Which files of the todoImplementer board go to the other PC, and which come in.

The run root holds 200 GB of work trees; the board only needs the small JSON
files. A card that a PC has not finished stays with that PC, because its work
tree is there: the other PC sees it as cancelled, so it does not start it a
second time, and that note never comes back over the real one.
"""

from __future__ import annotations

import json
import shutil
from pathlib import Path

FINISHED = {"shipped", "done_manually", "failed", "cancelled"}
MAX_BYTES = 1_000_000
STAYS = "unfinished on "
# What describes one PC: its sessions, its speed, its memory of transcripts.
LOCAL = {
    "sessions-scan.json", "sessions-phone.json", "test-durations.json", "usage-memo.json",
    "usage-probe.json", "app-errors.json", "stalls.json", "stalls-held.json", "stalls.jsonl",
}  # fmt: skip


def _state(run: Path) -> dict[str, object] | None:
    try:
        raw = json.loads((run / "state.json").read_text())
    except (OSError, ValueError):
        return None
    return raw if isinstance(raw, dict) else None


def _small(folder: Path) -> list[Path]:
    return [
        p for p in folder.glob("*.json") if p.is_file() and p.stat().st_size < MAX_BYTES
    ]


def export(root: Path, out: Path, me: str) -> None:
    """Copy what the other PC needs from the run root to ``out``."""
    out.mkdir(parents=True, exist_ok=True)
    for file in sorted([*root.glob("*.json"), *root.glob("*.jsonl")]):
        if file.name not in LOCAL:
            shutil.copy2(file, out)
    if (root / "kept").is_dir():
        shutil.copytree(root / "kept", out / "kept", dirs_exist_ok=True)
    for path in sorted(root.glob("*/state.json")):
        run, state = path.parent, _state(path.parent)
        if state is None or str(state.get("error") or "").startswith(STAYS):
            continue
        (out / run.name).mkdir(exist_ok=True)
        for file in _small(run):
            shutil.copy2(file, out / run.name)
        if state.get("stage") not in FINISHED:
            state |= {"stage": "cancelled", "error": f"{STAYS}{me}: it goes on there"}
            (out / run.name / "state.json").write_text(
                json.dumps(state, indent=2) + "\n"
            )


def absorb(incoming: Path, root: Path) -> None:
    """Copy an export of the other PC over the run root."""
    root.mkdir(parents=True, exist_ok=True)
    for item in sorted(incoming.iterdir()):
        if item.is_dir() and (item / "state.json").is_file():
            mine = _state(root / item.name)
            if mine is not None and mine.get("stage") not in FINISHED:
                continue
        if item.is_dir():
            shutil.copytree(item, root / item.name, dirs_exist_ok=True)
        else:
            shutil.copy2(item, root)
