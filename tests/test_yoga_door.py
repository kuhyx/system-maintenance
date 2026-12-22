"""The door for a new PC (setup/yoga_door.py), against a real server on loopback.

kuhy, 2026-12-22: the desktop lets the Yoga in and a Claude session sets it up.
What must hold: the code never crosses the network, a wrong code gets nothing
and ten of them lock the door, a right knock pins the host key, shuts the door
and starts exactly one session. The shell half (the knock in
setup/yoga_bootstrap.sh) runs here against the same server, so the two files
cannot drift apart in what they hash.
"""

from __future__ import annotations

import argparse
import importlib.util
import ipaddress
import os
import re
import stat
import subprocess
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from contextlib import contextmanager
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[1]
TARGET = "127.0.0.1:2222"


@pytest.fixture
def door(tmp_path, monkeypatch):
    spec = importlib.util.spec_from_file_location("yoga_door", ROOT / "setup/yoga_door.py")
    m = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(m)
    monkeypatch.setattr(m, "STATE", tmp_path / "state")
    monkeypatch.setattr(m, "log", lambda text: None)
    # No test may read the real user manager or restart the real unit.
    monkeypatch.setattr(m, "session_env", lambda: dict(os.environ))
    monkeypatch.setenv("YOGA_DOOR_LAUNCH", f"sh -c 'echo \"$1|$2\" >> {tmp_path}/launched' x")
    return m


@contextmanager
def serving(m, allow="127.0.0.0/8"):
    server = m.DoorServer(("127.0.0.1", 0), ipaddress.ip_network(allow), TARGET)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        yield server, thread
    finally:
        server.shutdown()
        server.server_close()
        thread.join(5)


def http(server, path, form=None):
    data = urllib.parse.urlencode(form).encode() if form is not None else None
    url = f"http://127.0.0.1:{server.server_address[1]}{path}"
    try:
        with urllib.request.urlopen(urllib.request.Request(url, data=data), timeout=5) as r:
            return r.status, r.read().decode()
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode()


def nonce_of(server):
    status, script = http(server, "/y")
    assert status == 200
    return re.search(r"NONCE='([0-9a-f]+)'", script).group(1)


def knock(m, server, code, user="arch", hostkey=None, nonce=None):
    hostkey = hostkey or m.public_key()
    nonce = nonce or nonce_of(server)
    form = {"user": user, "hostkey": hostkey, "nonce": nonce, "mac": m.digest(code, nonce, user, hostkey)}
    return (*http(server, "/hello", form), nonce)


def mode(path):
    return stat.S_IMODE(path.stat().st_mode)


def test_the_script_is_served_filled_in_and_without_the_code(door):
    with serving(door) as (server, _):
        status, script = http(server, "/y")
        assert status == 200
        assert not re.search(r"__[A-Z]+__", script)
        assert f"DOOR='127.0.0.1:{server.server_address[1]}'" in script
        assert f"PUBKEY='{door.public_key()}'" in script
        assert door.code() not in script
        assert subprocess.run(["bash", "-n"], input=script, text=True, check=False).returncode == 0


def test_an_error_is_a_script_that_fails(door):
    with serving(door) as (server, _):
        status, body = http(server, "/nothing")
        assert status == 403
        run = subprocess.run(["bash"], input=body, text=True, capture_output=True, check=False)
        assert run.returncode == 1 and "no such page" in run.stderr


def test_a_caller_outside_the_home_network_gets_nothing(door):
    with serving(door, allow="10.9.0.0/16") as (server, _):
        status, body = http(server, "/y")
        assert status == 403 and "home network only" in body
        assert door.public_key() not in body
        assert http(server, "/hello", {"user": "arch"})[0] == 403
        assert not door.paired()


def test_a_wrong_code_gets_nothing_and_ten_lock_the_door(door):
    right = door.code()
    wrong = "000000" if right != "000000" else "111111"
    with serving(door) as (server, _):
        for n in range(1, door.MAX_WRONG + 1):
            status, body, _ = knock(door, server, wrong)
            assert status == 403 and f"{door.MAX_WRONG - n} tries left" in body
            assert bool(door.read("locked")) == (n == door.MAX_WRONG)
        assert http(server, "/y")[0] == 403
        nonce = next(iter(server.nonces))  # one from before the lock
        status, body, _ = knock(door, server, right, nonce=nonce)
        assert status == 403 and "locked" in body
    assert not door.paired() and not server.let_in
    assert not (door.STATE / "known_hosts").exists()


def test_a_broken_request_is_refused_and_is_not_a_wrong_code(door):
    code = door.code()
    with serving(door) as (server, _):
        assert knock(door, server, code, nonce="ab" * 8)[0] == 400  # a number the door never gave
        assert knock(door, server, code, user="a;reboot")[0] == 400
        assert knock(door, server, code, hostkey="ssh-rsa AAAA")[0] == 400
        assert http(server, "/hello", {})[0] == 400
        assert door.read("wrong") == "" and not door.paired()


def test_a_right_knock_pins_the_key_and_shuts_the_door(door):
    code, key = door.code(), door.public_key()
    with serving(door) as (server, thread):
        status, body, nonce = knock(door, server, code)
        assert status == 200
        assert body.strip() == door.digest(code, nonce, "ok")  # the door proves it has the code too
        thread.join(5)
        assert not thread.is_alive() and server.let_in
    assert door.read("known_hosts") == f"[127.0.0.1]:2222 {key}"
    info = door.paired()
    assert (info["user"], info["host"], info["port"], info["hostkey"]) == ("arch", "127.0.0.1", 2222, key)
    prompt = (door.STATE / "yoga-setup.md").read_text()
    assert "arch@127.0.0.1" in prompt and str(ROOT) in prompt
    assert not re.search(r"__[A-Z]+__", prompt) and code not in prompt
    assert mode(door.STATE) == 0o700
    for name in ("code", "id_ed25519", "known_hosts", "paired.json", "yoga-setup.md"):
        assert mode(door.STATE / name) == 0o600, name


def test_a_second_pc_is_not_let_in(door):
    code = door.code()
    server = door.DoorServer(("127.0.0.1", 0), ipaddress.ip_network("127.0.0.0/8"), TARGET)
    door.pair("arch", "127.0.0.1", door.public_key(), TARGET)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        status, body = http(server, "/y")
        assert status == 403 and "closed" in body
        form = {"user": "eve", "hostkey": door.public_key(), "nonce": "0" * 16, "mac": "0" * 64}
        assert http(server, "/hello", form)[0] == 403
        assert door.paired()["user"] == "arch" and code not in body
    finally:
        server.shutdown()
        server.server_close()
        thread.join(5)


def test_ssh_uses_the_pinned_key_or_nothing(door):
    door.pair("kuhy", "192.168.1.50", door.public_key())
    assert door.read("known_hosts").startswith("192.168.1.50 ssh-ed25519 ")
    argv = door.ssh_argv(door.paired(), [], ["true"])
    joined = " ".join(argv)
    assert argv[-2:] == ["kuhy@192.168.1.50", "true"] and "-p 22" in joined
    assert f"UserKnownHostsFile={door.STATE / 'known_hosts'}" in joined
    for must in ("StrictHostKeyChecking=yes", "GlobalKnownHostsFile=/dev/null", "IdentityAgent=none",
                 "IdentitiesOnly=yes", "BatchMode=yes", "-F /dev/null", f"-i {door.STATE / 'id_ed25519'}"):
        assert must in joined, must


def test_ssh_refuses_when_no_pc_is_paired(door, capsys):
    assert door.main(["ssh", "--", "true"]) == 1
    assert "no PC is paired" in capsys.readouterr().err


def serve_in_thread(door, monkeypatch):
    """cmd_serve on a free port; returns (thread, result list, the server)."""
    made, result = [], []

    class Recorded(door.DoorServer):
        def __init__(self, *args):
            super().__init__(*args)
            made.append(self)

    monkeypatch.setattr(door, "DoorServer", Recorded)
    args = argparse.Namespace(bind="127.0.0.1", port=0, allow="127.0.0.0/8", ssh_target=TARGET)
    thread = threading.Thread(target=lambda: result.append(door.cmd_serve(args)), daemon=True)
    thread.start()
    for _ in range(100):
        if made:
            break
        time.sleep(0.05)
    return thread, result, made[0]


def test_serve_starts_one_session_and_then_stays_shut(door, monkeypatch, tmp_path):
    thread, result, server = serve_in_thread(door, monkeypatch)
    assert knock(door, server, door.code())[0] == 200
    thread.join(10)
    assert result == [0]
    launched = (tmp_path / "launched").read_text().splitlines()
    assert launched == [f"{door.STATE / 'yoga-setup.md'}|{ROOT}"]
    assert "yoga-setup.md" in (door.STATE / "launch.log").read_text()
    # A restart of the service finds the marker: no second door, no second session.
    args = argparse.Namespace(bind="127.0.0.1", port=0, allow=None, ssh_target="")
    assert door.cmd_serve(args) == 0
    assert (tmp_path / "launched").read_text().splitlines() == launched


def test_the_shell_knock_and_the_door_agree(door, monkeypatch, tmp_path):
    """The real knock() of yoga_bootstrap.sh against the real door."""
    key = door.public_key()
    wrong = "000000" if door.code() != "000000" else "111111"
    harness = (
        'set -euo pipefail\nsource <(sed \'$d\' "$1")\n'  # all but the last line, which is: main "$@"
        'cut() { if [[ "${*: -1}" == /etc/ssh/ssh_host_ed25519_key.pub ]]; then printf "%s\\n" "$HOSTKEY";'
        ' else command cut "$@"; fi; }\nknock "$2" arch\n'
    )
    thread, result, server = serve_in_thread(door, monkeypatch)

    def shell_knock(code):
        script = tmp_path / "y.sh"
        script.write_text(http(server, "/y")[1])
        return subprocess.run(["bash", "-c", harness, "x", str(script), code], capture_output=True, text=True,
                              env={**os.environ, "HOSTKEY": key}, check=False)

    bad = shell_knock(wrong)
    assert bad.returncode == 1 and "wrong code (9 tries left)" in bad.stderr
    assert not door.paired()
    good = shell_knock(door.code())
    assert good.returncode == 0, good.stderr
    thread.join(10)
    assert result == [0] and door.paired()["hostkey"] == key


def test_reset_forgets_the_pc_the_key_and_the_code(door, monkeypatch, capsys):
    old_key = door.public_key()
    door.code()
    door.pair("arch", "127.0.0.1", old_key, TARGET)
    door.write_private("locked", "x\n")
    real_run, calls = subprocess.run, []

    def run(argv, **kwargs):
        if argv[0] == "systemctl":
            calls.append(argv)
            return subprocess.CompletedProcess(argv, 0, "", "")
        return real_run(argv, **kwargs)

    monkeypatch.setattr(door.subprocess, "run", run)
    assert door.main(["--bind", "192.168.1.10", "reset"]) == 0
    assert calls == [["systemctl", "--user", "restart", "yoga-door.service"]]
    assert not door.paired() and not door.read("known_hosts") and not door.read("locked")
    assert door.public_key() != old_key
    assert f"curl 192.168.1.10:7411/y | sudo bash -s {door.code()}" in capsys.readouterr().out


def test_status_says_open_paired_or_locked(door, capsys):
    assert door.main(["--bind", "192.168.1.10", "status"]) == 0
    out = capsys.readouterr().out
    assert out.startswith("open, 0 wrong codes") and f"-s {door.code()}" in out
    door.write_private("locked", "x\n")
    door.main(["status"])
    assert capsys.readouterr().out.startswith("locked")
    door.pair("arch", "127.0.0.1", door.public_key(), TARGET)
    door.main(["status"])
    assert capsys.readouterr().out.startswith("paired with arch@127.0.0.1 port 2222")


def test_the_session_gets_the_display_the_user_manager_has_now(tmp_path, monkeypatch):
    """A door started at boot, before the desktop, has no DISPLAY of its own."""
    spec = importlib.util.spec_from_file_location("yoga_door_env", ROOT / "setup/yoga_door.py")
    m = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(m)
    fake = tmp_path / "bin"
    fake.mkdir()
    (fake / "systemctl").write_text("#!/bin/sh\nprintf 'DISPLAY=:7\\nXAUTHORITY=/x/.Xauthority\\nNOT_THIS=1\\n'\n")
    (fake / "systemctl").chmod(0o755)
    monkeypatch.setenv("PATH", f"{fake}:{os.environ['PATH']}")
    monkeypatch.delenv("DISPLAY", raising=False)
    env = m.session_env()
    assert (env["DISPLAY"], env["XAUTHORITY"]) == (":7", "/x/.Xauthority")
    assert "NOT_THIS" not in env and env["PATH"].startswith(str(fake))


def test_the_unit_runs_the_door_until_a_pc_is_paired():
    unit = (ROOT / "systemd/yoga-door.service").read_text()
    assert "ExecStart=/usr/bin/python3 __REPO__/setup/yoga_door.py serve" in unit
    assert "ConditionPathExists=!%h/.local/state/yoga-door/paired.json" in unit
