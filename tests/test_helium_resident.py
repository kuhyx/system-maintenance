"""The decisions of bin/helium_resident.py; no browser and no desktop here."""

from __future__ import annotations

import json
import os
import subprocess
import sys
import time
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "bin"))
import helium_resident as hr


@pytest.fixture
def proc():
    p = subprocess.Popen(["/usr/bin/sleep", "60"])
    yield p
    p.kill()
    p.wait()


@pytest.fixture
def profile(tmp_path: Path, proc, monkeypatch) -> Path:
    monkeypatch.setattr(hr, "HOSTS", tmp_path / "hosts")
    d = tmp_path / "net.imput.helium"
    d.mkdir()
    os.symlink(f"my-pc-{proc.pid}", d / "SingletonLock")
    return d


def exe(pid: int) -> str:
    return os.readlink(f"/proc/{pid}/exe")


def test_running_pid_is_the_holder_of_the_profile(profile, proc):
    assert hr.running_pid(profile, exe(proc.pid)) == proc.pid
    # After a crash the link stays, and another program may have the number.
    assert hr.running_pid(profile, "/opt/helium-browser-bin/helium") is None
    assert hr.running_pid(profile / "none") is None


def flags_with(tmp_path: Path, *dirs: Path) -> Path:
    flags = tmp_path / "flags.conf"
    flags.write_text("--password-store=basic\n--load-extension=" + ",".join(map(str, dirs)) + "\n")
    return flags


def age(profile: Path, seconds: float) -> None:
    then = time.time() + seconds
    os.utime(profile / "SingletonLock", (then, then), follow_symlinks=False)


def test_stale_after_a_change_of_flags_or_extension(tmp_path, profile, proc):
    old = tmp_path / "ext-1"
    old.mkdir()
    (old / "manifest.json").write_text("{}")
    link = tmp_path / "current"
    link.symlink_to(old)
    flags = flags_with(tmp_path, old, link, tmp_path / "gone")
    age(profile, 5)  # Helium started after all of this.
    assert not hr.is_stale(proc.pid, flags, profile)

    age(profile, -5)
    assert hr.is_stale(proc.pid, flags, profile)

    # Each of them alone is enough; the others look old.
    for changed in ("flags.conf", "current", "ext-1/manifest.json"):
        names = {"flags.conf": flags, "current": link, "ext-1/manifest.json": old / "manifest.json"}
        real = Path.lstat

        def lstat(self, names=names, changed=changed, real=real):
            st = real(self)
            if self.name == "SingletonLock" or self == names[changed]:
                return st
            return os.stat_result((*st[:7], 0, 0, 0))

        with pytest.MonkeyPatch.context() as m:
            m.setattr(Path, "lstat", lstat)
            assert hr.is_stale(proc.pid, flags, profile), changed


def test_stale_after_a_new_block_list(tmp_path, profile, proc):
    flags = tmp_path / "none.conf"
    assert not hr.is_stale(proc.pid, flags, profile)
    hr.HOSTS.write_text("0.0.0.0 example.com\n")
    os.utime(hr.HOSTS, (time.time() - 60,) * 2)
    age(profile, -30)
    # The guard touches the file (new ctime), but the list is the old one.
    hr.HOSTS.chmod(0o644)
    assert not hr.is_stale(proc.pid, flags, profile)
    hr.HOSTS.write_text("0.0.0.0 example.com\n0.0.0.0 example.org\n")
    assert hr.is_stale(proc.pid, flags, profile)


def test_a_file_written_into_an_extension_folder_is_no_update(tmp_path, profile, proc):
    ext = tmp_path / "ext"
    ext.mkdir()
    (ext / "manifest.json").write_text("{}")
    flags = flags_with(tmp_path, ext)
    time.sleep(0.05)
    age(profile, 0)
    time.sleep(0.05)
    (ext / "log.txt").write_text("x")
    assert not hr.is_stale(proc.pid, flags, profile)


def test_downloads(tmp_path):
    part = tmp_path / "a.iso.crdownload"
    assert not hr.downloads(os.getpid())
    with part.open("w"):
        assert hr.downloads(os.getpid())


def test_count_windows_sees_each_workspace_and_floating_ones():
    win = {"window_properties": {"class": "Helium"}}
    other = {"window_properties": {"class": "Terminator"}}
    tree = {"nodes": [{"nodes": [win, other]}, {"floating_nodes": [win]}, {"window_properties": None}]}
    assert hr.count_windows(tree) == 2


def test_no_answer_of_i3_is_no_zero(monkeypatch, tmp_path):
    fake = tmp_path / "i3-msg"
    fake.write_text("#!/bin/sh\nexit 1\n")
    fake.chmod(0o755)
    monkeypatch.setenv("PATH", f"{tmp_path}:/usr/bin")
    assert hr.window_count({"PATH": os.environ["PATH"]}) is None


@pytest.mark.parametrize(("windows", "lock", "loading", "ends"), [
    (0, False, False, True),
    (1, False, False, False),  # He uses it.
    (None, False, False, False),  # i3 did not answer.
    (0, True, False, False),  # pacman is in the middle of the update.
    (0, False, True, False),  # A download runs on without a window.
])
def test_only_a_hidden_helium_is_restarted(monkeypatch, tmp_path, proc, windows, lock, loading, ends):
    monkeypatch.setattr(hr, "is_stale", lambda _pid: True)
    monkeypatch.setattr(hr, "desktop_env", lambda: {"DISPLAY": ":0"})
    monkeypatch.setattr(hr, "window_count", lambda _env: windows)
    monkeypatch.setattr(hr, "downloads", lambda _pid: loading)
    monkeypatch.setattr(hr, "PACMAN_LOCK", tmp_path / "db.lck")
    if lock:
        (tmp_path / "db.lck").touch()
    hr.end_if_stale(proc.pid)
    assert (proc.poll() is not None or hr.wait_for_end(proc.pid, 0)) is ends


def test_prepare_keeps_the_other_settings_and_brings_the_tabs_back(tmp_path):
    (tmp_path / "Default").mkdir()
    prefs = tmp_path / "Default" / "Preferences"
    # Helium stores half an emoji in some page titles.
    text = '{"profile":{"exit_type":"Crashed","name":"x \\ud83d"},"big":13443102938926981}'
    prefs.write_text(text)
    hr.prepare(tmp_path)
    want = json.loads(text)
    want["profile"]["exit_type"] = "Normal"
    assert json.loads(prefs.read_text()) == want
    assert prefs.stat().st_mode & 0o777 == 0o600
    assert json.loads((tmp_path / "Local State").read_text()) == {"background_mode": {"enabled": True}}


def test_prepare_leaves_a_damaged_file_to_helium(tmp_path):
    (tmp_path / "Default").mkdir()
    prefs = tmp_path / "Default" / "Preferences"
    prefs.write_text('{"profile":')
    hr.prepare(tmp_path)
    assert prefs.read_text() == '{"profile":'
