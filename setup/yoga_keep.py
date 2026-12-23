#!/usr/bin/env python3
"""A lasting way into the PC that the door (setup/yoga_door.py) let in.

    yoga_keep.py <name>

Run it while the door is open on that PC: `ssh <name>` works from then on, also
when the door is shut. setup/yoga_keep.sh is the part that runs over there.
"""
from __future__ import annotations

import re
import shlex
import subprocess
import sys
from pathlib import Path

import yoga_door


def keep_config(name: str, info: dict) -> None:
    """`ssh <name>` on this PC: its own key, and the host key the door pinned."""
    home = Path.home() / ".ssh"
    hosts = home / f"pc-{name}.hosts"
    hosts.write_text(f"{name} {info['hostkey']}\n", encoding="utf-8")
    begin, end = f"# pc {name}: written by setup/yoga_keep.py", f"# end of pc {name}"
    block = "\n".join((
        begin, f"Host {name}", f"    HostName {info['host']}", f"    Port {info['port']}", f"    User {info['user']}",
        f"    IdentityFile {home / f'pc-{name}'}", "    IdentitiesOnly yes", "    IdentityAgent none",
        f"    HostKeyAlias {name}", f"    UserKnownHostsFile {hosts}", "    StrictHostKeyChecking yes",
        "    ConnectTimeout 15", "    ServerAliveInterval 30", end)) + "\n"
    config = home / "config"
    old = config.read_text(encoding="utf-8") if config.is_file() else ""
    old = re.sub(rf"\n?{re.escape(begin)}\n.*?{re.escape(end)}\n", "", old, flags=re.DOTALL)
    new = config.with_name("config.new")
    new.write_text((old.rstrip("\n") + "\n\n" if old.strip() else "") + block, encoding="utf-8")
    new.chmod(0o600)
    new.replace(config)


def keep(name: str) -> int:
    """The paired PC lets this PC in for good; its door may close after that."""
    info = yoga_door.paired()
    if not info or not yoga_door.read("known_hosts"):
        print("yoga-keep: no PC is paired", file=sys.stderr)
        return 1
    if not re.fullmatch(r"[a-z][a-z0-9-]{0,30}", name):
        print("yoga-keep: the name is small letters, digits and -", file=sys.stderr)
        return 1
    key = Path.home() / ".ssh" / f"pc-{name}"
    key.parent.mkdir(mode=0o700, exist_ok=True)
    if not key.is_file():
        subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", f"pc-{name}", "-f", str(key)],
                       check=True, stdin=subprocess.DEVNULL)
    pub = " ".join(key.with_suffix(".pub").read_text(encoding="utf-8").split()[:2])
    # ssh joins the words for a remote shell, so each one is quoted.
    there = shlex.join(["sudo", "-n", "bash", "-s", "--", info["user"], str(yoga_door.lan()[1]), pub])
    script = (yoga_door.REPO / "setup/yoga_keep.sh").read_text(encoding="utf-8")
    if subprocess.run(yoga_door.ssh_argv(info, [], [there]), input=script, text=True, check=False).returncode:
        print("yoga-keep: that PC did not take the lasting access", file=sys.stderr)
        return 1
    keep_config(name, info)
    if subprocess.run(["ssh", "-o", "BatchMode=yes", name, "sudo -n true"], stdin=subprocess.DEVNULL,
                      check=False).returncode:
        print(f"yoga-keep: `ssh {name}` does not work", file=sys.stderr)
        return 1
    print(f"`ssh {name}` works from now on, also after the door is closed")
    return 0


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit((__doc__ or "").strip())
    sys.exit(keep(sys.argv[1]))
