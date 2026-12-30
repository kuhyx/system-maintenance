"""Tests for `session-resume close / background / restore --closed` (2026-12-23).

kuhy: "make it so closing the desktop even while I use it and then restoring it
restores it completely ... my opened claude terminal sessions ... should move to
background and continue working". The night lockdown and away mode stop the
display manager; until then nothing was saved for that, and a tab whose Claude
runs in tmux was saved as an empty shell.
"""

from __future__ import annotations

import shutil
import subprocess
import sys
import time
from pathlib import Path

import pytest

import _session_resume_closed as closed
import _session_resume_core as core
import _session_resume_io as io
import _session_resume_plan as plan
import session_resume as sr

SOCK = "/tmp/tmux-1000/todoimpl"
AT = {"socket": SOCK, "session": "ti-s-t1"}


def proc(pid: int, ppid: int, cmd: list[str], uuid: str = "") -> core.Proc:
    return core.Proc(pid=pid, ppid=ppid, cmdline=cmd, cwd="/home/u/src/a", term_uuid=uuid)


def tmux_procs() -> dict[int, core.Proc]:
    ps = [proc(100, 1, ["/usr/bin/python", "/usr/bin/terminator"]),
          proc(101, 100, ["/usr/bin/zsh"], "t1"),
          proc(102, 101, ["tmux", "-L", "todoimpl", "attach-session", "-t", "=ti-s-t1:"], "t1"),
          proc(50, 1, ["/usr/bin/tmux", "-D", "-L", "todoimpl"]),
          proc(60, 50, ["systemd-run", "--user"]),
          proc(61, 60, ["claude"])]
    return {p.pid: p for p in ps}


def tabs_snap(*tabs: dict, **more: object) -> dict:
    return {"taken": time.time(), "i3_pid": 7,
            "windows": [{"kind": "terminator", "workspace": "1", "tabs": list(tabs)}], **more}


@pytest.fixture
def state(tmp_path: Path, monkeypatch) -> Path:
    for name, file in (("SNAPSHOT", "snapshot.json"), ("CLOSED_SNAPSHOT", "closed.json"),
                       ("BOOT_SNAPSHOT", "boot.json")):
        monkeypatch.setattr(sr, name, tmp_path / file)
    for name, file in (("SNAPSHOT", "snapshot.json"), ("CLOSED_SNAPSHOT", "closed.json")):
        monkeypatch.setattr(closed, name, tmp_path / file)
    monkeypatch.setattr(sr, "STATE", tmp_path)
    monkeypatch.setattr(sr, "live_i3", lambda: ("sock", 7))
    monkeypatch.setattr(io, "live_i3", lambda: ("sock", 7))
    monkeypatch.setattr(closed, "uptime_of", lambda _pid: 9999.0)
    return tmp_path


def test_a_tab_on_tmux_remembers_its_session_and_attaches_again() -> None:
    procs = tmux_procs()
    sessions = {61: {"sessionId": "sid", "kind": "interactive", "entrypoint": "cli", "status": "busy"}}
    tab = core.tab_entry(procs, core.children_of(procs), 101, sessions, {102: {**AT, "pane": 60}})
    assert tab == {"cwd": "/home/u/src/a", "claude": "sid", "busy": True, "tmux": AT}
    cmd = plan.tab_command(tab, "/bin/zsh")
    assert cmd == ("cd /home/u/src/a 2>/dev/null; tmux -S /tmp/tmux-1000/todoimpl attach-session -t "
                   "'=ti-s-t1:'; exec /bin/zsh -i")


@pytest.mark.parametrize("shell", ["zsh", "bash"])
def test_a_real_shell_runs_the_tmux_line_to_its_end(tmp_path: Path, shell: str) -> None:
    """zsh dropped the whole line at a bare "=ti-s-t1:", and the window closed at once."""
    real = shutil.which(shell)
    if not real:
        pytest.skip(f"no {shell} here")
    for name in ("tmux", "last"):
        (tmp_path / name).write_text(f'#!/bin/sh\necho {name} "$@"\n')
        (tmp_path / name).chmod(0o755)
    cmd = plan.tab_command({"cwd": str(tmp_path), "claude": "sid", "tmux": AT}, str(tmp_path / "last"))
    out = subprocess.run([real, "-c", cmd], capture_output=True, text=True, check=False,
                         env={"PATH": f"{tmp_path}:/usr/bin:/bin", "HOME": str(tmp_path)})
    assert out.stdout.splitlines() == [f"tmux -S {SOCK} attach-session -t =ti-s-t1:", "last -i"], out.stderr


def test_tmux_clients_asks_each_socket_in_use(monkeypatch) -> None:
    asked = []
    monkeypatch.setattr(io.os, "getuid", lambda: 1000)
    monkeypatch.setattr(io, "run", lambda argv, **_k: asked.append(argv[2]) or "102 60 ti-s-t1\n")
    assert io.tmux_clients(tmux_procs()) == {102: {**AT, "pane": 60}}
    assert asked == [SOCK]


def test_a_tab_whose_tmux_session_ended_reopens_the_conversation() -> None:
    tab = {"cwd": "/p", "claude": "sid", "busy": True, "tmux": dict(AT)}
    same = plan.without_dead_tmux(tabs_snap(dict(tab)), lambda *_a: False, rebooted=False)
    assert same["windows"][0]["tabs"] == [{"cwd": "/p", "claude": "sid", "busy": False}]
    # After a reboot cc_revive.py opens the session itself: never a second one.
    boot = plan.without_dead_tmux(tabs_snap(dict(tab)), lambda *_a: False, rebooted=True)
    assert boot["windows"][0]["tabs"] == [{"cwd": "/p", "claude": None, "busy": False}]
    live = plan.without_dead_tmux(tabs_snap(dict(tab)), lambda *a: a == (SOCK, "ti-s-t1"), rebooted=False)
    assert live["windows"][0]["tabs"] == [tab]


def test_a_browser_brings_its_tabs_back_but_an_app_window_does_not() -> None:
    assert plan.reopen_cmdline(["/usr/lib/chromium/chromium", "--x"])[1] == "--restore-last-session"
    app = ["/usr/lib/chromium/chromium", "--app=http://localhost:8776"]
    assert plan.reopen_cmdline(app) == app
    assert plan.reopen_cmdline(["keepassxc"]) == ["keepassxc"]
    # Started hidden by helium_resident.py, then opened: its window comes back.
    hidden = ["/opt/helium-browser-bin/helium", "--no-startup-window", "--keep-alive-for-test"]
    assert plan.reopen_cmdline(hidden) == [hidden[0], "--restore-last-session", "--keep-alive-for-test"]


def test_a_flag_with_spaces_stays_one_argument() -> None:
    # The LeetGuard window: chromium writes its command line as one string.
    joined = ["/usr/lib/chromium/chromium --host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE localhost, "
              "EXCLUDE 127.0.0.1 --no-proxy-server --x=1 https://a.b/c /home/u/f.pdf"]
    assert core.split_cmdline(joined, exists=lambda _p: False) == [
        "/usr/lib/chromium/chromium",
        "--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE localhost, EXCLUDE 127.0.0.1",
        "--no-proxy-server", "--x=1", "https://a.b/c", "/home/u/f.pdf"]


def test_a_process_that_hides_its_environment_is_seen() -> None:
    # KeePassXC (not dumpable) was missing from every snapshot.
    code = "import ctypes,time; ctypes.CDLL(None).prctl(4, 0); print('up', flush=True); time.sleep(30)"
    child = subprocess.Popen([sys.executable, "-c", code], stdout=subprocess.PIPE)
    try:
        assert child.stdout and child.stdout.readline() == b"up\n"
        with pytest.raises(PermissionError):
            Path(f"/proc/{child.pid}/environ").read_bytes()
        assert io.read_procs()[child.pid].cmdline[1] == "-c"
    finally:
        child.kill()
        child.wait()


def test_close_saves_the_desktop_and_ends_the_browser_cleanly(state: Path, monkeypatch) -> None:
    browser = subprocess.Popen(["sleep", "30"])
    app = {"kind": "app", "workspace": "2", "wm_class": "Helium", "cmdline": ["/opt/helium"], "cwd": "/",
           "pid": browser.pid}
    monkeypatch.setattr(io, "take_snapshot", lambda: tabs_snap() | {"windows": [app]})
    assert sr.main(["close"]) == 0
    assert browser.wait(5) == -15
    saved = sr.load(state / "closed.json")
    assert saved["max_age"] == core.CLOSED_MAX_AGE and saved["note"] == core.CLOSED_NOTE


def test_close_falls_back_to_the_last_minute_when_i3_hangs(state: Path, monkeypatch) -> None:
    sr.save(tabs_snap({"cwd": "/p", "claude": None, "busy": False}), state / "snapshot.json")
    monkeypatch.setattr(io, "take_snapshot", lambda: None)
    assert sr.main(["close"]) == 0
    assert sr.load(state / "closed.json")["windows"][0]["tabs"][0]["cwd"] == "/p"


def test_close_never_loses_a_desktop_that_waits_for_its_login(state: Path, monkeypatch) -> None:
    sr.save(tabs_snap(i3_pid=3), state / "closed.json")
    monkeypatch.setattr(io, "take_snapshot", lambda: tabs_snap(windows=[]))
    monkeypatch.setattr(io, "live_i3", lambda: None)  # locked again with no desktop
    assert sr.main(["close"]) == 0
    monkeypatch.setattr(io, "live_i3", lambda: ("sock", 7))
    monkeypatch.setattr(closed, "uptime_of", lambda _pid: 20.0)  # closed during the reopening
    assert sr.main(["close"]) == 0
    assert sr.load(state / "closed.json")["i3_pid"] == 3
    monkeypatch.setattr(closed, "uptime_of", lambda _pid: 4000.0)  # an old file nobody reopened
    assert sr.main(["close"]) == 0
    assert sr.load(state / "closed.json")["i3_pid"] == 7


def test_background_moves_only_busy_sessions_outside_tmux(state: Path, monkeypatch) -> None:
    ran = []
    monkeypatch.setattr(io, "run", lambda argv, **_k: ran.append(argv) or "")
    monkeypatch.setattr(io, "live_i3", lambda: None)
    monkeypatch.setattr(io, "read_sessions", dict)
    sr.save(tabs_snap({"cwd": "/p", "claude": "aaaaaaaa-1", "busy": True},
                      {"cwd": "/q", "claude": "bbbbbbbb-2", "busy": False},
                      {"cwd": "/r", "claude": "cccccccc-3", "busy": True, "tmux": AT},
                      note="go on"), state / "closed.json")
    assert sr.main(["background"]) == 0
    new = [a for a in ran if "new-session" in a]
    assert len(new) == 1 and new[0][new[0].index("-s") + 1] == "ti-s-aaaaaaaa"
    assert "claude --resume aaaaaaaa-1" in new[0][-1] and "go on" in new[0][-1]
    tabs = sr.load(state / "closed.json")["windows"][0]["tabs"]
    assert tabs[0]["tmux"]["session"] == "ti-s-aaaaaaaa" and "tmux" not in tabs[1]


def test_background_never_starts_a_second_claude_on_a_live_session(state: Path, monkeypatch) -> None:
    ran = []
    monkeypatch.setattr(io, "run", lambda argv, **_k: ran.append(argv) or "")
    monkeypatch.setattr(io, "live_i3", lambda: None)
    monkeypatch.setattr(io, "read_sessions", lambda: {5: {"sessionId": "sid"}})
    monkeypatch.setattr(closed, "gone", lambda pids, _s: pids)
    sr.save(tabs_snap({"cwd": "/p", "claude": "sid", "busy": True}), state / "closed.json")
    assert sr.main(["background"]) == 0
    assert not [a for a in ran if "new-session" in a]


def test_restore_closed_runs_only_when_a_desktop_was_closed(state: Path, monkeypatch) -> None:
    seen = []
    monkeypatch.setattr(sr, "restore", lambda _log, path: seen.append(path) or 0)
    assert sr.main(["restore", "--closed"]) == 0
    assert seen == []
    sr.save(tabs_snap(), state / "closed.json")
    assert sr.main(["restore", "--closed"]) == 0
    assert seen == [state / "closed.json"]


def test_a_boot_restore_leaves_a_closed_desktop_to_the_login() -> None:
    assert core.boot_skip({"taken": 1000.0}, boot_time=2000.0, planned=False, closed=True)


def test_restore_skips_an_app_the_login_started_and_shows_the_old_workspace(state, monkeypatch) -> None:
    snap = {"taken": time.time(), "i3_pid": 3, "focused": "4", "windows": [
        {"kind": "app", "workspace": "2", "wm_class": c, "cmdline": [c], "cwd": "/"} for c in ("a", "b")]}
    snap["windows"] += [{"kind": "tray", "cmdline": [c], "cwd": "/"} for c in ("nm-applet", "flameshot")]
    sr.save(snap, state / "closed.json")
    tree = {"type": "workspace", "name": "1", "nodes": [{"window": 5, "window_properties": {"class": "a"}}]}
    ran, steps = [], []
    monkeypatch.setattr(sr, "i3_tree", lambda _s: tree)
    monkeypatch.setattr(sr.time, "sleep", lambda _s: None)
    monkeypatch.setattr(sr, "run", lambda argv, **_k: ran.append(argv) or "")
    monkeypatch.setattr(sr, "run_step", lambda step, *_a: steps.append(step.wait_class or step.argv[0]))
    monkeypatch.setattr(sr, "read_procs", lambda: {1: proc(1, 0, ["nm-applet"])})
    assert sr.main(["restore", "--closed"]) == 0
    assert steps == ["b", "flameshot"] and ran[-1][-2:] == ["workspace", "4"]
    assert (state / "closed.restored.json").exists() and not (state / "closed.json").exists()


def test_windows_of_one_process_go_back_to_their_own_workspaces(monkeypatch) -> None:
    tree = {"type": "workspace", "name": "1", "nodes": [
        {"window": 5, "name": "Inbox", "window_properties": {"class": "h"}},
        {"window": 6, "name": "Docs", "window_properties": {"class": "h"}}]}
    ran: list = []
    monkeypatch.setattr(sr, "i3_tree", lambda _s: tree)
    monkeypatch.setattr(sr.time, "sleep", lambda _s: None)
    monkeypatch.setattr(sr, "run", lambda argv, **_k: ran.append(argv[-1]))
    sr.move_by_title([{"title": "Inbox", "workspace": "2"}, {"title": "Docs", "workspace": "3"}], "h", "s")
    assert ran == ["[id=5] move to workspace 2", "[id=6] move to workspace 3"]


TREE = """
xwininfo: Window id: 0x79b (the root window) (has no name)

  Root window id: 0x79b (the root window) (has no name)
  Parent window id: 0x0 (none)
     3 children:
     0x600072 (has no name): ("i3-frame" "i3-frame")  3840x22+0+2138  +0+2138
        2 children:
        0xc0000a "i3bar for output DP-1": ("bar-0" "i3bar")  3840x22+0+0  +0+2138
        0xc00006 "i3bar for output HDMI-1": ("bar-0" "i3bar")  2560x22+0+0  +3840+1418
           2 children:
           0x3800007 "vesktop": ("vesktop" "Vesktop")  18x18+2540+2  +6380+1420
              1 child:
              0x3800008 (has no name): ()  1x1+-1+-1  +6379+1419
           0x3200008 "flameshot": ("flameshot" "flameshot")  18x18+2480+2  +6320+1420
     0x111111 "other": ("other" "Other")  10x10+0+0  +0+0
        1 child:
        0x111112 (has no name): ()  10x10+0+0  +0+0
"""


def test_the_tray_icons_are_found(monkeypatch) -> None:
    pid = {str(0x3800007): "4", str(0x3200008): "5"}
    monkeypatch.setattr(io, "run", lambda argv, **_k: TREE if argv[0] == "xwininfo"
                        else f"_NET_WM_PID(CARDINAL) = {pid[argv[2]]}")
    assert io.tray_pids({}) == [4, 5]


def test_an_app_in_the_tray_comes_back_to_the_tray() -> None:
    procs = {4: proc(4, 1, ["/opt/vesktop/vesktop"]), 5: proc(5, 1, ["flameshot"]), 6: proc(6, 1, ["win"])}
    wins = [core.I3Window(xid=1, wm_class="Win", title="w", workspace="1", pid=6)]
    snap = core.build_snapshot(wins, {}, procs, {}, now=0, i3_pid=1, tray=[4, 5, 6])
    assert [(w["kind"], w["cmdline"]) for w in snap["windows"]] == [
        ("app", ["win"]), ("tray", ["/opt/vesktop/vesktop"]), ("tray", ["flameshot"])]
    steps = plan.restore_plan(snap, now=1, shell="zsh")
    assert [s.argv for s in steps] == [["win"], ["/opt/vesktop/vesktop", "--start-minimized"], ["flameshot"]]
    # Its window is open at the next close: it must not start in the tray then.
    assert plan.tray_cmdline(steps[1].argv, window=True) == ["/opt/vesktop/vesktop"]


def test_core_and_script_agree_on_the_file() -> None:
    assert core.CLOSED_SNAPSHOT.name == "closed.json"
