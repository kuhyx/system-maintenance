#!/usr/bin/env python3
"""Show and hide KeePassXC on the right-hand screen, never over a film.

``toggle`` is the key ($mod+p): it shows the window, or hides it and gives the
focus back. ``place`` is the i3 rule for a window that has just opened.
``remember`` is for ``keepassxc_key.sh``, which has just started KeePassXC: it
keeps which window had the focus before.

The window goes to the rightmost screen that shows no full-screen mpv. It gets
there with ``move container to workspace``: ``scratchpad show`` would first end
the full screen of the window that has the focus.
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
from pathlib import Path
from typing import Any

Node = dict[str, Any]
SIZE = (1100, 750)
MARK = "_keepassxc_placed"  # i3 does not show a mark that starts with "_"


def i3(*args: str) -> Any:
    """Ask i3 and return its JSON answer."""
    out = subprocess.run(["i3-msg", *args], capture_output=True, text=True, check=False)
    return json.loads(out.stdout or "null")


def windows(node: Node) -> list[Node]:
    """Every window at or below ``node``."""
    found = [node] if node.get("window") else []
    for child in [*node.get("nodes", []), *node.get("floating_nodes", [])]:
        found += windows(child)
    return found


def workspaces(node: Node) -> list[Node]:
    """Every workspace in the tree, the hidden scratchpad one too."""
    if node.get("type") == "workspace":
        return [node]
    return [w for child in node.get("nodes", []) for w in workspaces(child)]


def is_class(window: Node, name: str) -> bool:
    """Whether the window class is ``name``, in any case."""
    return (window.get("window_properties", {}).get("class") or "").lower() == name


def is_dialog(window: Node) -> bool:
    """Whether this is a question of KeePassXC and not its main window."""
    return window.get("window_type") == "dialog" or bool(
        window.get("window_properties", {}).get("transient_for")
    )


def film_on(workspace: Node) -> bool:
    """Whether a full-screen mpv covers this workspace."""
    return any(
        w.get("fullscreen_mode") and is_class(w, "mpv") for w in windows(workspace)
    )


def target(outputs: list[Node], by_name: dict[str, Node]) -> str | None:
    """Name the workspace to use: on the rightmost screen without a film."""
    shown = [o for o in outputs if o["active"] and o["current_workspace"] in by_name]
    # i3's own "global" full screen (mode 2) covers every screen.
    for output in shown:
        for window in windows(by_name[output["current_workspace"]]):
            if window.get("fullscreen_mode") == 2 and is_class(window, "mpv"):
                return None
    free = [o for o in shown if not film_on(by_name[o["current_workspace"]])]
    if not free:
        return None
    return max(free, key=lambda o: o["rect"]["x"])["current_workspace"]


def show(ours: list[Node], workspace: str) -> None:
    """Float these windows in the middle of ``workspace``."""
    name = workspace.replace("\\", "\\\\").replace('"', '\\"')
    for window in ours:
        size = "" if is_dialog(window) else f"resize set {SIZE[0]} px {SIZE[1]} px, "
        i3(
            f"[con_id={window['id']}] floating enable, "
            f'move container to workspace "{name}", '
            f"{size}move position center, mark --add {MARK}_{window['id']}"
        )


def place(ours: list[Node], where: dict[int, str], goal: str | None) -> None:
    """Put each new window where it belongs, and the focus on it."""
    for window in ours:
        # A window in the scratchpad is hidden on purpose.
        old = f"{MARK}_{window['id']}" in window.get("marks", [])
        if goal is None or old or where[window["id"]] == "__i3_scratch":
            continue
        show([window], goal)
        # i3 gives no focus to a window it opens on the other screen, and the
        # next thing kuhy does is type the password.
        i3(f"[con_id={window['id']}] focus")


def focus_file() -> Path:
    """Where the window that had the focus before is kept."""
    return Path(os.environ.get("XDG_RUNTIME_DIR", "/tmp")) / "keepassxc-toggle-focus"


def program() -> str:
    """The quick start of ``setup/fast_apps.sh``, or else the plain one."""
    fast = Path.home() / ".local/bin/keepassxc"
    return str(fast) if os.access(fast, os.X_OK) else "keepassxc"


def remember() -> int:
    """Keep the focus of the tree that ``keepassxc_key.sh`` saved."""
    saved = focus_file().with_name("keepassxc-toggle-tree")
    tree = json.loads(saved.read_text(encoding="utf-8") or "null") or {}
    saved.unlink()
    focused = next((w["id"] for w in windows(tree) if w["focused"]), "")
    focus_file().write_text(str(focused), encoding="utf-8")
    return 0


def main(action: str) -> int:
    """Run ``toggle`` or ``place``."""
    tree = i3("-t", "get_tree")
    if not tree:
        print("i3 does not answer", file=sys.stderr)
        return 1
    spaces = workspaces(tree)
    by_name = {w["name"]: w for w in spaces}
    where = {w["id"]: s["name"] for s in spaces for w in windows(s)}
    everything = windows(tree)
    ours = [w for w in everything if is_class(w, "keepassxc") and w["id"] in where]
    ids = [w["id"] for w in ours]
    outputs = i3("-t", "get_outputs")
    goal = target(outputs, by_name)
    seen = {o["current_workspace"] for o in outputs if o["active"]}

    if action == "place":
        place(ours, where, goal)
        return 0

    def in_view(con: int) -> bool:
        space = by_name[where[con]]
        covered = any(w.get("fullscreen_mode") for w in windows(space))
        return where[con] in seen and not covered

    before = focus_file()
    if any(in_view(i) for i in ids):
        had_focus = any(w["focused"] for w in ours)
        for con in ids:
            i3(f"[con_id={con}] move scratchpad")
        if had_focus and before.exists():
            old = before.read_text(encoding="utf-8")
            # Only a window still in view: the focus must not turn a workspace.
            if old.isdigit() and where.get(int(old)) in seen:
                i3(f"[con_id={old}] focus")
        before.unlink(missing_ok=True)
        return 0

    if goal is None:
        subprocess.run(
            ["notify-send", "KeePassXC", "🎬 Fullscreen"],
            check=False,
        )
        return 0
    focused = next((w["id"] for w in everything if w["focused"]), "")
    before.write_text(str(focused), encoding="utf-8")
    if ids:
        show(ours, goal)
        # A question goes last, on top: it waits for an answer.
        i3(f"[con_id={max(ours, key=is_dialog)['id']}] focus")
    else:
        # Not running, or closed to the tray: a second start opens its window,
        # and the i3 rule places it.
        subprocess.Popen([program()], start_new_session=True)
    return 0


if __name__ == "__main__":
    if len(sys.argv) != 2 or sys.argv[1] not in ("toggle", "place", "remember"):
        sys.exit("usage: keepassxc_toggle.py toggle|place|remember")
    sys.exit(remember() if sys.argv[1] == "remember" else main(sys.argv[1]))
