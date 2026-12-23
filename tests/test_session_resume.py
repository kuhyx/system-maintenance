"""Tests for session_resume: what was open before a display restart comes back.

2026-12-07 19:47: gpu-hang-recover restarted the display manager after a
nouveau fault. That killed every window of the X session, among them
Terminator windows with Claude sessions working in them. session_resume
saves which windows were open (Terminator tabs with their folder and Claude
session, other apps with their command line) and reopens them on the same
i3 workspaces after the new login.
"""

from __future__ import annotations

import json
from pathlib import Path

import _session_resume_core as core
import _session_resume_plan as plan_mod
import session_resume as sr

HOME = "/home/u"


def proc(pid: int, ppid: int, cmd: list[str], cwd: str = HOME, *,
         uuid: str = "", cgroup: str = "/user.slice/user-1000.slice/session-3.scope") -> core.Proc:
    return core.Proc(pid=pid, ppid=ppid, cmdline=cmd, cwd=cwd, term_uuid=uuid, cgroup=cgroup)


def procs_fixture() -> dict[int, core.Proc]:
    ps = [
        proc(100, 1, ["/usr/bin/python", "/usr/bin/terminator"]),
        # Window A, two tabs: a shell in ~/src/a, and Claude (busy) in ~/src/b.
        proc(101, 100, ["/usr/bin/zsh"], "/home/u/src/a", uuid="urn:uuid:t1"),
        proc(102, 100, ["/usr/bin/zsh"], "/home/u/src/b", uuid="urn:uuid:t2"),
        proc(103, 102, ["claude", "--debug-file", "x"], "/home/u/src/b", uuid="urn:uuid:t2"),
        proc(104, 103, ["bash", "-c", "make"], "/home/u/src/b", uuid="urn:uuid:t2"),
        # Window B: Claude idle, started through sh -c (a continuation tab).
        proc(110, 100, ["sh", "-c", "claude ..."], "/home/u/src/c", uuid="urn:uuid:t3"),
        proc(111, 110, ["claude"], "/home/u/src/c", uuid="urn:uuid:t3"),
        # A browser in an app scope, and a unit-managed window.
        proc(200, 1, ["/usr/lib/helium/helium", "--flag"], HOME,
             cgroup="/user.slice/user-1000.slice/user@1000.service/app.slice/app-helium-1.scope"),
        proc(300, 1, ["python3", "/x/locker.py"], HOME,
             cgroup="/user.slice/user-1000.slice/user@1000.service/app.slice/workout-locker.service"),
    ]
    return {p.pid: p for p in ps}


SESSIONS = {
    103: {"sessionId": "sid-b", "cwd": "/home/u/src/b", "kind": "interactive",
          "entrypoint": "cli", "status": "busy"},
    111: {"sessionId": "sid-c", "cwd": "/home/u/src/c", "kind": "interactive",
          "entrypoint": "cli", "status": "idle"},
}

TERMS = {
    "urn:uuid:t1": {"window": "urn:uuid:wA", "title": "◐ fix the build"},
    "urn:uuid:t2": {"window": "urn:uuid:wA", "title": "◐ fix the build"},
    "urn:uuid:t3": {"window": "urn:uuid:wB", "title": "✳ Claude Code"},
}

I3_WINDOWS = [
    core.I3Window(xid=11, workspace="4", wm_class="Terminator", title="◑ fix the build", pid=100),
    core.I3Window(xid=12, workspace="1", wm_class="Terminator", title="✳ Claude Code", pid=100),
    core.I3Window(xid=21, workspace="2", wm_class="helium", title="Inbox", pid=200),
    core.I3Window(xid=22, workspace="3", wm_class="helium", title="Docs", pid=200),
    core.I3Window(xid=31, workspace="5", wm_class="locker", title="Workout", pid=300),
    core.I3Window(xid=41, workspace="6", wm_class="pacman-yay-gui", title="Pacman", pid=400),
    core.I3Window(xid=51, workspace=None, wm_class="i3bar", title="i3bar", pid=None),
]


def snap() -> dict:
    return core.build_snapshot(I3_WINDOWS, TERMS, procs_fixture(), SESSIONS, now=1000.0, i3_pid=77)


def test_terminator_windows_keep_their_workspace_and_tabs() -> None:
    wins = [w for w in snap()["windows"] if w["kind"] == "terminator"]
    assert [w["workspace"] for w in wins] == ["4", "1"]
    a, b = wins
    assert a["tabs"] == [
        {"cwd": "/home/u/src/a", "claude": None, "busy": False},
        {"cwd": "/home/u/src/b", "claude": "sid-b", "busy": True},
    ]
    assert b["tabs"] == [{"cwd": "/home/u/src/c", "claude": "sid-c", "busy": False}]


def test_orphan_with_the_tab_uuid_does_not_hide_the_tab_shell() -> None:
    # 2026-12-13: an Xvfb started from a Claude tab, reparented to init, with a
    # lower pid than the tab's shell, made the tab look like it had no Claude.
    ps = procs_fixture()
    ps[50] = proc(50, 1, ["Xvfb", ":96"], "/home/u/src/b", uuid="urn:uuid:t2")
    s = core.build_snapshot(I3_WINDOWS, TERMS, ps, SESSIONS, now=0.0, i3_pid=1)
    tabs = [t for w in s["windows"] if w["kind"] == "terminator" for t in w["tabs"]]
    assert {"cwd": "/home/u/src/b", "claude": "sid-b", "busy": True} in tabs


def test_orphan_alone_still_counts_as_the_tab() -> None:
    ps = {50: proc(50, 1, ["Xvfb", ":96"], "/home/u/src/x", uuid="urn:uuid:t9")}
    assert core.terminal_shells(ps) == {"urn:uuid:t9": 50}


def test_spinner_glyphs_do_not_break_the_title_match() -> None:
    assert core.norm_title("◐ fix the build") == core.norm_title("◑ fix the build")
    assert core.norm_title("✳ Claude Code") == "claude code"


def test_apps_once_per_process_and_not_unit_managed() -> None:
    apps = [w for w in snap()["windows"] if w["kind"] == "app"]
    assert apps == [{"kind": "app", "workspace": "2", "wm_class": "helium",
                     "cmdline": ["/usr/lib/helium/helium", "--flag"], "cwd": HOME, "pid": 200,
                     "title": "Inbox", "others": [{"title": "Docs", "workspace": "3"}]}]


def test_pacman_yay_gui_window_is_reopened_through_its_launcher() -> None:
    s = snap()
    assert s["pyg"] is True
    assert all(w.get("wm_class") != "pacman-yay-gui" for w in s["windows"])


def test_snapshot_records_time_and_i3() -> None:
    s = snap()
    assert s["taken"] == 1000.0 and s["i3_pid"] == 77


def test_terminator_window_with_unknown_title_still_restores() -> None:
    terms = {"urn:uuid:t1": {"window": "urn:uuid:wZ", "title": "renamed"}}
    s = core.build_snapshot(I3_WINDOWS, terms, procs_fixture(), SESSIONS, now=0.0, i3_pid=1)
    wins = [w for w in s["windows"] if w["kind"] == "terminator"]
    assert wins == [{"kind": "terminator", "workspace": None,
                     "tabs": [{"cwd": "/home/u/src/a", "claude": None, "busy": False}]}]


def test_tab_command_plain_shell_keeps_the_folder() -> None:
    cmd = plan_mod.tab_command({"cwd": "/home/u/my dir", "claude": None, "busy": False}, "/usr/bin/zsh")
    assert cmd == "cd '/home/u/my dir' 2>/dev/null; exec /usr/bin/zsh -i"


def test_tab_command_resumes_claude_through_the_interactive_shell() -> None:
    # `claude` is a zsh function adding kuhy's flags: run it via zsh -i.
    idle = plan_mod.tab_command({"cwd": "/p", "claude": "sid", "busy": False}, "/usr/bin/zsh")
    assert idle == "cd /p 2>/dev/null; /usr/bin/zsh -ic 'claude --resume sid'; exec /usr/bin/zsh -i"


def test_busy_claude_is_told_to_continue() -> None:
    busy = plan_mod.tab_command({"cwd": "/p", "claude": "sid", "busy": True}, "/usr/bin/zsh")
    assert "claude --resume sid" in busy
    assert "continue" in busy.lower()


def test_terminator_json_one_tab_and_many() -> None:
    one = plan_mod.terminator_json({"tabs": [{"cwd": "/p", "claude": None, "busy": False}]}, "/bin/zsh")
    assert list(one["layout"]) == ["p"]
    assert one["layout"]["p"] == [{"command": "cd /p 2>/dev/null; exec /bin/zsh -i"}]
    many = plan_mod.terminator_json({"tabs": [
        {"cwd": "/a/x", "claude": None, "busy": False},
        {"cwd": "/b/x", "claude": None, "busy": False},
    ]}, "/bin/zsh")
    assert list(many["layout"]) == ["1 x", "2 x"]


def test_restore_plan_order_and_pyg_last() -> None:
    plan = plan_mod.restore_plan(snap(), now=1060.0, shell="/bin/zsh")
    kinds = [(s.kind, s.workspace) for s in plan]
    assert kinds == [("terminator", "4"), ("terminator", "1"), ("app", "2"), ("pyg", None)]
    assert plan[2].argv == ["/usr/lib/helium/helium", "--restore-last-session", "--flag"]
    assert plan[0].wait_class == "Terminator"


def test_old_snapshot_restores_nothing() -> None:
    assert plan_mod.restore_plan(snap(), now=1000.0 + core.MAX_AGE + 1, shell="/bin/zsh") == []


def test_save_is_atomic_and_load_reads_it(tmp_path: Path) -> None:
    f = tmp_path / "state" / "snapshot.json"
    sr.save(snap(), f)
    assert json.loads(f.read_text())["i3_pid"] == 77
    assert sr.load(f)["taken"] == 1000.0
    assert sr.load(tmp_path / "missing.json") is None
    assert [p.name for p in f.parent.iterdir()] == ["snapshot.json"]


def test_i3_windows_from_tree() -> None:
    tree = {"type": "root", "nodes": [{"type": "output", "nodes": [
        {"type": "workspace", "name": "3", "nodes": [
            {"window": 5, "name": "t", "window_properties": {"class": "Terminator"}, "nodes": []}],
         "floating_nodes": [{"nodes": [
             {"window": 6, "name": "f", "window_properties": {"class": "mpv"}, "nodes": []}]}]},
    ]}]}
    got = core.i3_windows(tree, pid_of=lambda xid: xid * 10)
    assert got == [core.I3Window(5, "3", "Terminator", "t", 50), core.I3Window(6, "3", "mpv", "f", 60)]


def test_chromium_style_joined_cmdline_is_split() -> None:
    # Chromium-family browsers rewrite /proc/PID/cmdline as one string.
    joined = ["/opt/helium-browser-bin/helium --password-store=basic --load-extension=a,b"]
    assert core.split_cmdline(joined, exists=lambda p: p == "/opt/helium-browser-bin/helium") == [
        "/opt/helium-browser-bin/helium", "--password-store=basic", "--load-extension=a,b"]
    real = ["/opt/My App/app"]
    assert core.split_cmdline(real, exists=lambda p: p == "/opt/My App/app") == real


def test_lone_leftover_terminator_window_pairs_despite_a_new_title() -> None:
    # The D-Bus title was read a moment apart from i3's: "./run.sh" vs the prompt.
    terms = {"urn:uuid:t1": {"window": "urn:uuid:wZ", "title": "./run.sh"}}
    wins = [core.I3Window(9, "4", "Terminator", "kuhy@archlinux:~", 100)]
    s = core.build_snapshot(wins, terms, procs_fixture(), SESSIONS, now=0.0, i3_pid=1)
    assert s["windows"][0]["workspace"] == "4"


def entry(kind: str, content: object, stop: str | None = None) -> dict:
    msg: dict = {"role": kind, "content": content}
    if stop:
        msg["stop_reason"] = stop
    return {"type": kind, "message": msg}


def test_transcript_busy_states() -> None:
    tool_use = entry("assistant", [{"type": "tool_use", "id": "1", "name": "Bash", "input": {}}])
    tool_res = entry("user", [{"type": "tool_result", "tool_use_id": "1", "content": "ok"}])
    done = entry("assistant", [{"type": "text", "text": "Done."}], stop="end_turn")
    prompt = entry("user", "do the thing")
    stop = entry("user", [{"type": "text", "text": "[Request interrupted by user]"}])
    meta = {"type": "system", "subtype": "turn_duration"}
    assert core.transcript_busy([prompt, tool_use]) is True
    assert core.transcript_busy([tool_use, tool_res]) is True
    assert core.transcript_busy([tool_res, done, meta]) is False
    assert core.transcript_busy([done, prompt]) is True
    assert core.transcript_busy([tool_use, stop]) is False
    assert core.transcript_busy([]) is False


def busy_snap(busy: bool) -> dict:
    return {"taken": 1000.0, "windows": [{"kind": "terminator", "workspace": "1", "tabs": [
        {"cwd": "/p", "claude": "sid", "busy": busy},
        {"cwd": "/q", "claude": "other", "busy": False}]}]}


def test_planned_reboot_snapshot_carries_its_note_and_age() -> None:
    # 2026-12-07: a planned reboot (with boot tries) can take longer than
    # MAX_AGE, and busy sessions are told about the reboot, not a GPU fault.
    s = busy_snap(True) | {"note": "PC rebooted; go on", "max_age": 6 * 3600}
    plan = plan_mod.restore_plan(s, now=1000.0 + 3 * 3600, shell="/bin/zsh")
    cmd = plan[0].payload["layout"]["1 p"][0]["command"]
    assert "PC rebooted; go on" in cmd
    assert "GPU fault" not in cmd
    assert plan_mod.restore_plan(s, now=1000.0 + 7 * 3600, shell="/bin/zsh") == []


def test_merge_busy_keeps_a_session_busy_that_wrapped_up() -> None:
    merged = plan_mod.merge_busy(busy_snap(True), busy_snap(False))
    tabs = merged["windows"][0]["tabs"]
    assert tabs[0]["busy"] is True
    assert tabs[1]["busy"] is False
    assert plan_mod.merge_busy(None, busy_snap(False))["windows"][0]["tabs"][0]["busy"] is False


def test_cli_snapshot_out_note_merge_and_restore_path(tmp_path: Path, monkeypatch) -> None:
    out = tmp_path / "reboot.json"
    sr.save(busy_snap(True), out)
    monkeypatch.setattr(sr, "take_snapshot", lambda: busy_snap(False))
    assert sr.main(["snapshot", "--out", str(out), "--note", "N", "--max-age", "60", "--merge-busy"]) == 0
    got = sr.load(out)
    assert got["note"] == "N" and got["max_age"] == 60
    assert got["windows"][0]["tabs"][0]["busy"] is True
    seen = []
    monkeypatch.setattr(sr, "restore", lambda log, path: seen.append(path) or 0)
    assert sr.main(["restore", "--snapshot", str(out)]) == 0
    assert seen == [out]


def test_restored_program_gets_its_own_scope(tmp_path: Path, monkeypatch) -> None:
    # 2026-12-07 22:06: after the planned reboot, restore (a user service) opened
    # all four Terminator windows, then ended; systemd stopped what was left in
    # the service's cgroup, Terminator with it, and no Claude session came back.
    # Each program now starts in a scope of its own, outside the service.
    started = []
    monkeypatch.setattr(sr.subprocess, "Popen", lambda argv, **kw: started.append(argv))
    monkeypatch.setattr(sr, "run", lambda *a, **k: "")
    monkeypatch.setattr(sr, "_window_ids", lambda *a: set())
    monkeypatch.setattr(plan_mod.shutil, "which", lambda name: "/usr/bin/" + name)
    step = plan_mod.Step(kind="app", workspace=None, argv=["librewolf"], cwd=str(tmp_path))
    sr.run_step(step, "sock", {"XDG_RUNTIME_DIR": "/run/user/1000"}, lambda _m: None)
    assert started[0][:4] == ["/usr/bin/systemd-run", "--user", "--scope", "--collect"]
    assert started[0][-2:] == ["--", "librewolf"]


def test_without_systemd_run_the_program_starts_directly(tmp_path: Path, monkeypatch) -> None:
    started = []
    monkeypatch.setattr(sr.subprocess, "Popen", lambda argv, **kw: started.append(argv))
    monkeypatch.setattr(sr, "_window_ids", lambda *a: set())
    monkeypatch.setattr(plan_mod.shutil, "which", lambda name: None)
    step = plan_mod.Step(kind="app", workspace=None, argv=["librewolf"], cwd=str(tmp_path))
    sr.run_step(step, "sock", {"XDG_RUNTIME_DIR": "/run/user/1000"}, lambda _m: None)
    assert started == [["librewolf"]]
