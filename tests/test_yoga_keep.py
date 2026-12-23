"""The lasting way into a PC that the door let in: setup/yoga_keep.py here and
setup/yoga_keep.sh over there, against the real undo.sh of the door."""

from __future__ import annotations

import importlib
import ipaddress
import os
import stat
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[1]


def new_pc(tmp_path, sshd_was):
    """A stand-in for the new PC with the door open: the real undo.sh, and
    commands that only write down what they were asked."""
    root, home, bin_ = tmp_path / "root", tmp_path / "home", tmp_path / "bin"
    for d in (root / "etc/sudoers.d", root / "etc/ssh/sshd_config.d", root / "var/lib/yoga-door", home / ".ssh", bin_):
        d.mkdir(parents=True)
    for name in ("systemctl", "visudo", "chown"):
        (bin_ / name).write_text(f'#!/bin/sh\necho "{name} $*" >>"{tmp_path}/calls"\n')
        (bin_ / name).chmod(0o755)
    (home / ".ssh/authorized_keys").write_text("ssh-ed25519 MINE me@there\nssh-ed25519 DOOR yoga-door\n")
    if sshd_was == "off":
        (root / "etc/ssh/sshd_config.d/10-yoga-door.conf").write_text("PasswordAuthentication no\n")
    text = (ROOT / "setup/yoga_bootstrap.sh").read_text()
    for path in ("/var/lib/yoga-door", "/etc/sudoers.d", "/etc/ssh/sshd_config.d", "/etc/systemd/system"):
        text = text.replace(f"={path}", f"={root}{path}")
    harness = 'set -euo pipefail\nsource <(sed \'$d\' "$1")\nwrite_undo "$2" "$3"\n'
    script = tmp_path / "bootstrap.sh"
    script.write_text(text)
    env = {**os.environ, "PATH": f"{bin_}:{os.environ['PATH']}", "KEEP_ROOT": str(root), "KEEP_HOME": str(home)}
    subprocess.run(["bash", "-c", harness, "x", str(script), str(home), sshd_was], env=env, check=True)

    def run(*argv):
        (tmp_path / "calls").write_text("")
        done = subprocess.run(["bash", *map(str, argv)], env=env, capture_output=True, text=True, check=False)
        return done, (tmp_path / "calls").read_text()

    return root, home, run


@pytest.mark.parametrize("sshd_was", ["off", "on"])
def test_the_lasting_access_outlives_the_door_and_has_its_own_end(tmp_path, sshd_was):
    """kuhy, 2026-12-23, at the third line he had to type on one laptop: "why did
    you not make it once and just keep on using it"."""
    root, home, run = new_pc(tmp_path, sshd_was)
    keys, conf = home / ".ssh/authorized_keys", root / "etc/ssh/sshd_config.d/10-main-pc-access.conf"
    sudoers = root / "etc/sudoers.d/zz-main-pc-access"
    line = 'from="192.168.1.0/24" ssh-ed25519 KEPT main-pc-access'
    for _ in range(2):  # a second run changes nothing
        done, calls = run(ROOT / "setup/yoga_keep.sh", "arch", "192.168.1.0/24", "ssh-ed25519 KEPT")
        assert done.returncode == 0, done.stderr
        assert "systemctl enable --now sshd.service" in calls
        assert keys.read_text().splitlines().count(line) == 1

    done, calls = run(root / "var/lib/yoga-door/undo.sh")
    assert "is closed" in done.stdout and "sshd" not in calls
    assert keys.read_text().splitlines() == ["ssh-ed25519 MINE me@there", line]
    assert sudoers.read_text() == "arch ALL=(ALL:ALL) NOPASSWD: ALL\n"
    assert conf.exists() == (sshd_was == "off")

    done, calls = run(root / "var/lib/main-pc-access/undo.sh")
    assert "no access" in done.stdout
    assert keys.read_text().splitlines() == ["ssh-ed25519 MINE me@there"]
    assert not sudoers.exists() and not conf.exists()
    assert ("disable --now sshd.service" in calls) == (sshd_was == "off")


@pytest.mark.parametrize("net,key", [("any", "ssh-ed25519 KEPT"), ("192.168.1.0/24", 'x" ssh-rsa KEPT')])
def test_the_lasting_access_refuses_a_strange_network_or_key(tmp_path, net, key):
    root, home, run = new_pc(tmp_path, "off")
    assert run(ROOT / "setup/yoga_keep.sh", "arch", net, key)[0].returncode == 1
    assert not list((root / "etc/sudoers.d").iterdir()) and "main-pc" not in (home / ".ssh/authorized_keys").read_text()


def test_keep_writes_one_host_block_and_leaves_the_rest(monkeypatch, tmp_path):
    monkeypatch.syspath_prepend(str(ROOT / "setup"))
    keep, door = importlib.import_module("yoga_keep"), importlib.import_module("yoga_door")
    monkeypatch.setattr(door, "STATE", tmp_path / "state")
    monkeypatch.setattr(door, "log", lambda text: None)
    monkeypatch.setenv("HOME", str(tmp_path))
    monkeypatch.setattr(door, "lan", lambda: ("192.168.1.10", ipaddress.ip_network("192.168.1.0/24")))
    assert keep.keep("laptop") == 1  # no PC is paired
    door.pair("arch", "192.168.1.50", door.public_key())
    (tmp_path / ".ssh").mkdir()
    config = tmp_path / ".ssh/config"
    config.write_text("Host other\n    User me\n")
    real_run, calls = subprocess.run, []

    def run(argv, **kwargs):
        if argv[0] != "ssh":
            return real_run(argv, **kwargs)
        calls.append((argv, kwargs.get("input")))
        return subprocess.CompletedProcess(argv, 0)

    monkeypatch.setattr(keep.subprocess, "run", run)
    assert keep.keep("Bad Name") == 1
    assert keep.keep("laptop") == 0 and keep.keep("laptop") == 0
    pub = " ".join((tmp_path / ".ssh/pc-laptop.pub").read_text().split()[:2])
    assert calls[0][0][-1] == f"sudo -n bash -s -- arch 192.168.1.0/24 '{pub}'"
    assert calls[0][1] == (ROOT / "setup/yoga_keep.sh").read_text() and calls[1][0][-2] == "laptop"
    text = config.read_text()
    assert text.startswith("Host other\n    User me\n") and text.count("Host laptop\n") == 1 and stat.S_IMODE(config.stat().st_mode) == 0o600
    seen = real_run(["ssh", "-G", "-F", str(config), "laptop"], capture_output=True, text=True, check=True).stdout
    for must in ("hostname 192.168.1.50", "user arch", "hostkeyalias laptop", "stricthostkeychecking true"):
        assert must in seen, must
