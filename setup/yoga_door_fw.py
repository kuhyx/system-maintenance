#!/usr/bin/env python3
"""Let the home network through this PC's firewall to the door, while it is open.

The main PC drops each incoming connection its nftables rules do not name
(chain input, policy drop). The knock of the new PC was one of them: the
door answered this PC itself and nobody else. This adds one rule to each
such chain: accept tcp from the home network to the door's port. The rule
carries the comment "yoga-door" and is the last one of the chain, so it
overrides no drop the owner wrote.

It lives in the running firewall only, never in /etc/nftables.conf. A
reload of the firewall takes it away, so `keep` looks every 5 minutes and
puts it back; a reboot takes it away, and the door's start puts it back.

    yoga_door_fw.py keep <net> <port>   hold the rule; on SIGTERM take it out
    yoga_door_fw.py close               take the rule out (the unit's ExecStopPost)
    yoga_door_fw.py check               exit 1 when the firewall drops the knock

nft needs root: this runs `sudo -n nft`. With no nft, no such chain, or
no sudo without a password it changes nothing, and `check` says so.
It knows nftables only (ufw and firewalld write nftables rules too).
$YOGA_DOOR_NFT: another nft command (tests).
"""
from __future__ import annotations

import ipaddress
import json
import os
import re
import shlex
import shutil
import signal
import subprocess
import sys
import time

MARK = "yoga-door"
EVERY = 300
NAME_RE = re.compile(r"[A-Za-z0-9_.-]{1,64}")


class NoLook(Exception):
    """The firewall could not be read (no root without a password)."""


def nft_argv() -> list[str] | None:
    """How to run nft as root, or None when this PC has no nft."""
    custom = os.environ.get("YOGA_DOOR_NFT")
    if custom:
        return shlex.split(custom)
    if not shutil.which("nft"):
        return None
    return ["nft"] if os.geteuid() == 0 else ["sudo", "-n", "nft"]


def nft(*args: str) -> str:
    argv = nft_argv() or []
    try:
        out = subprocess.run([*argv, *args], capture_output=True, text=True, check=False, timeout=30,
                             stdin=subprocess.DEVNULL)
    except (OSError, subprocess.SubprocessError) as e:
        raise NoLook(str(e)) from e
    if out.returncode != 0:
        raise NoLook(((out.stderr or out.stdout).strip().splitlines() or ["nft failed"])[-1])
    return out.stdout


def look() -> tuple[list[dict], list[dict]]:
    """(the IPv4 input chains, the door's rules in them), from one nft call."""
    if nft_argv() is None:
        return [], []
    try:
        items = json.loads(nft("-j", "-a", "list", "ruleset") or "{}").get("nftables", [])
    except ValueError as e:
        raise NoLook(f"nft gave no JSON: {e}") from e
    chains = [c for c in (i.get("chain") for i in items)
              if c and c.get("hook") == "input" and c.get("family") in ("inet", "ip")
              and all(NAME_RE.fullmatch(str(c.get(k, ""))) for k in ("family", "table", "name"))]
    where = {(c["family"], c["table"], c["name"]) for c in chains}
    rules = [r for r in (i.get("rule") for i in items)
             if r and r.get("comment") == MARK and (r.get("family"), r.get("table"), r.get("chain")) in where]
    return chains, rules


def blocked(chains: list[dict], rules: list[dict]) -> list[dict]:
    """The chains that drop the knock: policy drop and no rule of the door."""
    have = {(r["family"], r["table"], r["chain"]) for r in rules}
    return [c for c in chains if c.get("policy") == "drop" and (c["family"], c["table"], c["name"]) not in have]


def open_door(net: str, port: int) -> int:
    """Add the rule where it is missing. The count of rules added."""
    todo = blocked(*look())
    for c in todo:
        nft("add", "rule", c["family"], c["table"], c["name"], "ip", "saddr", net, "tcp", "dport", str(port),
            "accept", "comment", f'"{MARK}"')
    return len(todo)


def close_door() -> int:
    """Take each rule of the door out. The count of rules removed."""
    rules = look()[1]
    for r in rules:
        nft("delete", "rule", r["family"], r["table"], r["chain"], "handle", str(r["handle"]))
    return len(rules)


def say(text: str) -> None:
    print(f"yoga-door: {text}", flush=True)


def cmd_keep(net: str, port: int) -> int:
    """Says a line each time it adds the rule, and once for each new fault."""
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    fault = ""
    try:
        while True:
            try:
                if open_door(net, port):
                    say(f"the firewall lets {net} reach port {port}")
                fault = ""
            except NoLook as e:
                if str(e) != fault:
                    fault = str(e)
                    say(f"cannot read this PC's firewall ({e}): if it drops port {port}, the new PC cannot knock")
            time.sleep(EVERY)
    finally:
        try:
            if close_door():
                say("the firewall rule of the door is gone")
        except NoLook as e:
            say(f"could not take the firewall rule out ({e}): run `{sys.argv[0]} close`")


def cmd_check(tries: int = 10) -> int:
    """The door opens its rule a moment after it starts: look for 10 seconds."""
    for left in range(tries, 0, -1):
        try:
            chains, rules = look()
        except NoLook as e:
            say(f"cannot read this PC's firewall ({e}); if it drops incoming connections, the new PC cannot knock")
            return 2
        bad = blocked(chains, rules)
        if not bad:
            say("the firewall lets the home network reach the door" if rules
                else "nftables has no input chain with policy drop here: nothing to open")
            return 0
        if left > 1:
            time.sleep(1)
    names = ", ".join(f"{c['family']} {c['table']} {c['name']}" for c in bad)
    say(f"THE FIREWALL DROPS THE KNOCK ({names}): is yoga-door.service running? "
        "`journalctl --user -u yoga-door` says why")
    return 1


def main(argv: list[str]) -> int:
    if argv[:1] == ["keep"] and len(argv) == 3:
        try:
            net, port = ipaddress.ip_network(argv[1]), int(argv[2])
        except ValueError:
            net, port = ipaddress.ip_network("0.0.0.0/0"), 0
        if net.version != 4 or not net.is_private or net.prefixlen < 8 or not 1024 <= port <= 65535:
            say(f"not a home network and a port: {argv[1]} {argv[2]}")
            return 2
        return cmd_keep(str(net), port)
    if argv == ["close"]:
        try:
            close_door()
        except NoLook as e:
            say(f"could not take the firewall rule out ({e})")
            return 1
        return 0
    if argv == ["check"]:
        return cmd_check()
    print((__doc__ or "").strip(), file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
