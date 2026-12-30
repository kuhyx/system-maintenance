"""session-resume never starts a game: Steam comes back without its "-applaunch"."""

from __future__ import annotations

import _session_resume_plan as plan_mod

STEAM = "/home/u/.local/share/Steam"
GAME = f"{STEAM}/steamapps/common/Counter-Strike Global Offensive/game/bin/linuxsteamrt64/cs2"
TRAY = {"kind": "tray", "cwd": STEAM, "cmdline": [
    f"{STEAM}/steamrt64/steam", "-steam-lifetime-fd=3", "-srt-logger-opened",
    "-applaunch", "730", "-netconport", "29210"]}
WINDOW = {"kind": "app", "workspace": "3", "wm_class": "steam", "title": "Steam", "cwd": STEAM,
          "cmdline": ["./steamwebhelper", "-nocrashdialog", "-steampid=1"]}


def app(cmd: str, cls: str) -> dict:
    return {"kind": "app", "workspace": "1", "wm_class": cls, "title": cls, "cwd": "/", "cmdline": [cmd]}


def argvs(*windows: dict) -> list[tuple[str, list[str]]]:
    plan = plan_mod.restore_plan({"taken": 1000.0, "windows": list(windows)}, now=1001.0, shell="/bin/zsh")
    return [(s.kind, s.argv) for s in plan]


def test_steam_in_the_tray_comes_back_without_the_game_it_once_started() -> None:
    assert argvs(TRAY) == [("tray", ["/usr/bin/steam", "-silent"])]


def test_steam_with_its_window_open_starts_once_and_on_its_workspace() -> None:
    assert argvs(TRAY, WINDOW) == argvs(WINDOW, TRAY) == [("app", ["/usr/bin/steam"])]
    step = plan_mod.restore_plan({"taken": 1.0, "windows": [WINDOW]}, now=2.0, shell="/bin/zsh")[0]
    assert (step.workspace, step.wait_class) == ("3", "steam")


def test_a_game_never_comes_back_and_other_apps_do() -> None:
    proton = r"Z:\home\u\steamapps\common\Game\game.exe"
    assert argvs(app(GAME, "cs2"), app(proton, "steam_app_1"), app("/usr/bin/gimp", "gimp")) == [
        ("app", ["/usr/bin/gimp"])]
