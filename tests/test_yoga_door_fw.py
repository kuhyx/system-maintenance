"""The firewall rule of the door (setup/yoga_door_fw.py), against a stub nft.

2026-12-22: the door was installed and answered this PC itself, but the
firewall of the main PC (nftables, chain input, policy drop) had no rule for
its port, so the knock of the Yoga would have timed out. What must hold: the
door adds one rule for the home network to each input chain that drops by
default, puts it back after a reload, takes out its own rule and no other
when it stops, and says so when it cannot.

The stub nft keeps the ruleset in a JSON file: no test touches the real one.
"""

from __future__ import annotations

import argparse
import importlib.util
import ipaddress
import json
import os
import signal
import subprocess
import sys
import threading
import time
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[1]
FW = ROOT / "setup/yoga_door_fw.py"
NET, PORT = "192.168.1.0/24", "7411"

STUB = r'''
import json, os, sys
state, args = sys.argv[1], sys.argv[2:]
with open(state) as f:
    d = json.load(f)
with open(state + ".calls", "a") as f:
    f.write(" ".join(args) + "\n")
if d.get("fail"):
    sys.exit("Error: Operation not permitted")
if args == ["-j", "-a", "list", "ruleset"]:
    print(json.dumps({"nftables": [{"chain": c} for c in d["chains"]] + [{"rule": r} for r in d["rules"]]}))
    sys.exit(0)  # a look writes nothing: it must not undo what the test wrote meanwhile
if args[:2] == ["add", "rule"]:
    family, table, chain, *expr = args[2:]
    rule = {"family": family, "table": table, "chain": chain, "handle": d["next"], "expr": " ".join(expr)}
    if "comment" in expr:
        rule["comment"] = expr[expr.index("comment") + 1].strip('"')
    d["next"] += 1
    d["rules"].append(rule)
elif args[:2] == ["delete", "rule"] and args[5] == "handle":
    d["rules"] = [r for r in d["rules"] if (r["family"], r["table"], r["chain"], str(r["handle"])) != (*args[2:5], args[6])]
else:
    sys.exit("stub nft: " + " ".join(args))
with open(state + ".new", "w") as f:
    json.dump(d, f)
os.replace(state + ".new", state)  # whole or not at all: the test reads while this writes
'''


def chain(family, table, name, hook, policy):
    return {"family": family, "table": table, "name": name, "hook": hook, "policy": policy}


@pytest.fixture
def fw(tmp_path, monkeypatch):
    """The module, and the ruleset of the main PC: input drops by default."""
    (tmp_path / "nft.py").write_text(STUB)
    state = tmp_path / "ruleset.json"
    state.write_text(json.dumps({"next": 10, "fail": False, "chains": [
        chain("inet", "filter", "input", "input", "drop"),
        chain("inet", "filter", "forward", "forward", "drop"),
        chain("inet", "filter", "output", "output", "accept"),
        chain("ip", "open", "input", "input", "accept"),
        chain("ip6", "six", "input", "input", "drop"),
    ], "rules": [{"family": "inet", "table": "filter", "chain": "input", "handle": 4, "comment": "ssh"}]}))
    monkeypatch.setenv("YOGA_DOOR_NFT", f"{sys.executable} {tmp_path / 'nft.py'} {state}")
    spec = importlib.util.spec_from_file_location("yoga_door_fw", FW)
    m = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(m)
    m.state = state
    return m


def rules(m):
    return json.loads(m.state.read_text())["rules"]


def door_rules(m):
    return [r for r in rules(m) if r.get("comment") == "yoga-door"]


def edit(m, **change):
    d = json.loads(m.state.read_text())
    d.update(change)
    new = Path(f"{m.state}.test")
    new.write_text(json.dumps(d))
    os.replace(new, m.state)


def test_one_rule_for_the_home_network_in_the_chain_that_drops(fw):
    assert fw.open_door(NET, int(PORT)) == 1
    assert [(r["family"], r["table"], r["chain"], r["expr"]) for r in door_rules(fw)] == [
        ("inet", "filter", "input", f'ip saddr {NET} tcp dport {PORT} accept comment "yoga-door"')]
    # A second look adds no second rule.
    assert fw.open_door(NET, int(PORT)) == 0
    assert len(door_rules(fw)) == 1


def test_a_pc_with_no_such_chain_is_left_alone(fw):
    edit(fw, chains=[chain("ip", "open", "input", "input", "accept"), chain("inet", "f", "forward", "forward", "drop")])
    assert fw.open_door(NET, int(PORT)) == 0
    assert door_rules(fw) == [] and fw.cmd_check(tries=1) == 0


def test_close_takes_out_the_rule_of_the_door_and_no_other(fw):
    fw.open_door(NET, int(PORT))
    assert fw.main(["close"]) == 0
    assert [r["comment"] for r in rules(fw)] == ["ssh"]
    assert fw.main(["close"]) == 0  # nothing left to take out: still fine


def test_check_tells_a_door_that_nobody_can_reach(fw, capsys):
    assert fw.cmd_check(tries=1) == 1
    assert "THE FIREWALL DROPS THE KNOCK (inet filter input)" in capsys.readouterr().out
    fw.open_door(NET, int(PORT))
    assert fw.cmd_check(tries=1) == 0
    assert "lets the home network reach the door" in capsys.readouterr().out


def test_with_no_root_it_changes_nothing_and_says_so(fw, capsys):
    edit(fw, fail=True)
    assert fw.cmd_check(tries=1) == 2
    assert "cannot read this PC's firewall (Error: Operation not permitted)" in capsys.readouterr().out
    assert fw.main(["close"]) == 1
    assert [r["comment"] for r in rules(fw)] == ["ssh"]


@pytest.mark.parametrize("net, port", [("0.0.0.0/0", "7411"), ("8.8.8.0/24", "7411"), ("192.168.1.0/24", "22"),
                                       ("192.168.1.0/24; flush ruleset", "7411"), ("fd00::/8", "7411")])
def test_only_a_home_network_and_a_high_port_get_a_rule(fw, monkeypatch, net, port):
    monkeypatch.setattr(fw, "cmd_keep", lambda net, port: 0)  # a wrong yes must fail here, not hold the rule for good
    assert fw.main(["keep", net, port]) == 2
    assert not Path(f"{fw.state}.calls").exists()


def wait_for(what, seconds=10.0):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        if what():
            return True
        time.sleep(0.05)
    return False


def test_keep_puts_the_rule_back_after_a_reload_and_takes_it_out_at_the_end(fw, tmp_path):
    code = (f"import importlib.util as u, sys\ns = u.spec_from_file_location('f', {str(FW)!r})\n"
            f"m = u.module_from_spec(s); s.loader.exec_module(m); m.EVERY = 0.1\nsys.exit(m.main(['keep', {NET!r}, {PORT!r}]))")
    said, lets = tmp_path / "keep.out", f"the firewall lets {NET} reach port {PORT}"
    with said.open("w") as out:
        keep = subprocess.Popen([sys.executable, "-c", code], stdout=out)
    try:
        # Wait for the line, not for the rule: the helper says it after nft is
        # done, and a SIGTERM between the two (a busy PC) left the line out.
        assert wait_for(lambda: said.read_text().count(lets) == 1, 30) and len(door_rules(fw)) == 1
        # A reload of the firewall loads the file again: the rule is gone.
        edit(fw, rules=[r for r in rules(fw) if r.get("comment") != "yoga-door"])
        assert wait_for(lambda: said.read_text().count(lets) == 2, 30) and len(door_rules(fw)) == 1
    finally:
        keep.send_signal(signal.SIGTERM)
    assert keep.wait(timeout=30) == 0
    assert [r["comment"] for r in rules(fw)] == ["ssh"]
    assert "is gone" in said.read_text()


@pytest.mark.parametrize("bind, want", [(None, [["keep", "127.0.0.0/8", "0"]]), ("127.0.0.1", [])])
def test_the_door_holds_the_rule_while_it_is_open_on_the_home_network(tmp_path, monkeypatch, bind, want):
    spec = importlib.util.spec_from_file_location("yoga_door", ROOT / "setup/yoga_door.py")
    door = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(door)
    monkeypatch.setattr(door, "STATE", tmp_path / "state")
    monkeypatch.setattr(door, "log", lambda text: None)
    monkeypatch.setattr(door, "lan", lambda: ("127.0.0.1", ipaddress.ip_network("127.0.0.0/8")))
    real, started, stopped, made = subprocess.Popen, [], [], []

    class Helper:
        def terminate(self):
            stopped.append(1)

    def popen(argv, *args, **kwargs):
        if str(FW) not in argv:
            return real(argv, *args, **kwargs)
        started.append(argv[argv.index(str(FW)) + 1:])
        return Helper()

    class Recorded(door.DoorServer):
        def __init__(self, *args):
            super().__init__(*args)
            made.append(self)

    monkeypatch.setattr(door.subprocess, "Popen", popen)
    monkeypatch.setattr(door, "DoorServer", Recorded)
    args = argparse.Namespace(bind=bind, port=0, allow=None, ssh_target="")
    thread = threading.Thread(target=door.cmd_serve, args=(args,), daemon=True)
    thread.start()
    assert wait_for(lambda: made)
    assert started == want and not stopped
    made[0].shutdown()
    thread.join(10)
    assert len(stopped) == len(want)


def test_the_unit_and_the_installer_know_the_rule():
    unit = (ROOT / "systemd/yoga-door.service").read_text()
    assert "ExecStopPost=-/usr/bin/python3 __REPO__/setup/yoga_door_fw.py close" in unit
    assert 'yoga_door_fw.py" check' in (ROOT / "bin/install_yoga_door.sh").read_text()
    assert os.access(FW, os.X_OK)
