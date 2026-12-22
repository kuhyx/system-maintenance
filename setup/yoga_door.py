#!/usr/bin/env python3
"""The door for a new PC: it knocks once with a code, and a Claude session sets it up.

This PC has no way into a new PC. So the owner types one line there:

    curl <this PC>:7411/y | sudo bash -s <code>

GET /y is setup/yoga_bootstrap.sh with the door's public ssh key in it: it
lets this PC in over ssh, with sudo and no password while the setup runs.
Then it POSTs /hello: its user, its ssh host key and a hash that
proves it has the code (the code itself is never sent). A right hash pins
that host key, closes the door and opens ONE Claude session on
setup/yoga_session_prompt.txt. Ten wrong hashes lock the door.

yoga_door.py <command>:
    serve     the door (systemd/yoga-door.service runs this)
    line      print the line to type on the new PC
    status    open, paired (and with whom) or locked
    reset     forget the PC, the key and the code: a new start
    ssh [-tt] -- <command>   run a command on the paired PC

State: ~/.local/state/yoga-door ($YOGA_DOOR_STATE). Home network only.
"""
from __future__ import annotations

import argparse
import hashlib
import hmac
import ipaddress
import json
import os
import re
import secrets
import shlex
import shutil
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs

REPO = Path(__file__).resolve().parent.parent
STATE = Path(os.environ.get("YOGA_DOOR_STATE") or Path.home() / ".local/state/yoga-door")
PORT = 7411
MAX_WRONG = 10
USER_RE = re.compile(r"[a-z_][a-z0-9_-]{0,31}")
KEY_RE = re.compile(r"ssh-ed25519 AAAAC3NzaC1lZDI1NTE5[A-Za-z0-9+/]{40,60}={0,2}")
HOST_RE = re.compile(r"[0-9A-Za-z.-]{1,64}(:[0-9]{1,5})?")
MAC_RE = re.compile(r"[0-9a-f]{64}")


def log(text: str) -> None:
    print(text, flush=True)


def state_dir() -> Path:
    STATE.mkdir(parents=True, exist_ok=True)
    os.chmod(STATE, 0o700)
    return STATE


def write_private(name: str, text: str) -> Path:
    """A state file only the owner can read."""
    path = state_dir() / name
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write(text)
    return path


def read(name: str) -> str:
    try:
        return (STATE / name).read_text(encoding="utf-8").strip()
    except OSError:
        return ""


def code() -> str:
    """The 6 digits typed on the new PC; kept until reset."""
    have = read("code")
    if not re.fullmatch(r"[0-9]{6}", have):
        have = "".join(secrets.choice("0123456789") for _ in range(6))
        write_private("code", have + "\n")
    return have


def public_key() -> str:
    """The door's own key pair, made on first use (no comment part)."""
    key = state_dir() / "id_ed25519"
    if not key.is_file():
        subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", "yoga-door", "-f", str(key)],
                       check=True, stdin=subprocess.DEVNULL)
    return " ".join(key.with_suffix(".pub").read_text(encoding="utf-8").split()[:2])


def paired() -> dict:
    try:
        return json.loads(read("paired.json"))
    except ValueError:
        return {}


def digest(*parts: str) -> str:
    """What both sides hash: each part on its own line."""
    return hashlib.sha256("".join(p + "\n" for p in parts).encode()).hexdigest()


def lan() -> tuple[str, ipaddress.IPv4Network]:
    """This PC's home address and network: the card with the default route
    (a real one, no VPN)."""
    def ip_json(*args: str) -> list:
        return json.loads(subprocess.run(["ip", "-j", "-4", *args], capture_output=True, text=True,
                                         check=True, timeout=10).stdout or "[]")
    route = ip_json("route", "get", "1.1.1.1")
    if not route:
        raise RuntimeError("no network yet")
    dev, src = route[0]["dev"], route[0].get("prefsrc", "")
    kind = Path(f"/sys/class/net/{dev}/type").read_text(encoding="utf-8").strip()
    if kind != "1" or not ipaddress.ip_address(src).is_private:
        raise RuntimeError(f"the default route is on {dev} ({src}): not a home network")
    for info in ip_json("addr", "show", "dev", dev)[0]["addr_info"]:
        if info["local"] == src:
            return src, ipaddress.ip_network(f"{src}/{info['prefixlen']}", strict=False)
    raise RuntimeError(f"{src} is not on {dev}")


def the_line(bind: str | None, port: int) -> str:
    return f"curl {bind or lan()[0]}:{port}/y | sudo bash -s {code()}"


def sh_error(text: str) -> str:
    """GET is piped into bash: an error must be a script too."""
    return f"printf '%s\\n' {shlex.quote('yoga-door: ' + text)} >&2; exit 1\n"


class Door(BaseHTTPRequestHandler):
    server_version, sys_version = "door", ""
    server: DoorServer

    def log_message(self, format: str, *args) -> None:
        log(f"{self.client_address[0]} {format % args}")

    def reply(self, status: int, text: str) -> None:
        body = text.encode()
        self.send_response(status)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def refused(self) -> str:
        """Why this caller is not let in right now, or ''."""
        if ipaddress.ip_address(self.client_address[0]) not in self.server.allow:
            return "the door answers the home network only"
        if read("locked"):
            return "the door is locked (too many wrong codes): `yoga_door.py reset` on the main PC"
        if paired():
            return "the door is closed: it let one PC in already (`yoga_door.py reset`)"
        return ""

    def do_GET(self) -> None:
        why = self.refused() or ("" if self.path == "/y" else "no such page: ask for /y")
        if why:
            return self.reply(403, sh_error(why))
        host = self.headers.get("Host", "")
        if not HOST_RE.fullmatch(host):
            host = f"{self.server.server_address[0]}:{self.server.server_address[1]}"
        nonce = secrets.token_hex(8)
        with self.server.lock:
            self.server.nonces[nonce] = time.monotonic()
            for old in sorted(self.server.nonces, key=self.server.nonces.get)[:-64]:
                del self.server.nonces[old]
        script = (REPO / "setup/yoga_bootstrap.sh").read_text(encoding="utf-8")
        for mark, value in (("__DOOR__", host), ("__PUBKEY__", public_key()), ("__NONCE__", nonce)):
            script = script.replace(mark, value)
        self.reply(200, script)

    def do_POST(self) -> None:
        why = self.refused() or ("" if self.path == "/hello" else "no such page")
        if why:
            return self.reply(403, why + "\n")
        try:
            size = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            size = -1
        if not 0 < size <= 2048:
            return self.reply(400, "bad request\n")
        form = parse_qs(self.rfile.read(size).decode("utf-8", "replace"))
        user, hostkey, nonce, mac = (form.get(k, [""])[0] for k in ("user", "hostkey", "nonce", "mac"))
        with self.server.lock:
            if paired():  # a knock that raced the first
                return self.reply(403, "the door is closed\n")
            if not (USER_RE.fullmatch(user) and KEY_RE.fullmatch(hostkey) and MAC_RE.fullmatch(mac)
                    and nonce in self.server.nonces):
                return self.reply(400, "bad request: fetch /y again and run it\n")
            if not hmac.compare_digest(mac, digest(code(), nonce, user, hostkey)):
                wrong = int(read("wrong") or 0) + 1
                write_private("wrong", f"{wrong}\n")
                if wrong >= MAX_WRONG:
                    write_private("locked", time.strftime("%F %T\n"))
                log(f"wrong code from {self.client_address[0]} ({wrong} of {MAX_WRONG})")
                return self.reply(403, f"wrong code ({max(MAX_WRONG - wrong, 0)} tries left)\n")
            del self.server.nonces[nonce]
            pair(user, self.client_address[0], hostkey, self.server.ssh_target)
            self.server.let_in = True
            self.reply(200, digest(code(), nonce, "ok") + "\n")
        threading.Thread(target=self.server.shutdown).start()


class DoorServer(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True

    def __init__(self, addr: tuple[str, int], allow: ipaddress.IPv4Network, ssh_target: str) -> None:
        super().__init__(addr, Door)
        self.allow, self.ssh_target = allow, ssh_target
        self.nonces: dict[str, float] = {}
        self.lock = threading.Lock()
        self.let_in = False


def pair(user: str, peer: str, hostkey: str, ssh_target: str = "") -> Path:
    """Pin the host key; write the marker and the session prompt."""
    host, _, port = (ssh_target or f"{peer}:22").rpartition(":")
    pattern = host if port == "22" else f"[{host}]:{port}"
    write_private("known_hosts", f"{pattern} {hostkey}\n")
    info = {"user": user, "host": host, "port": int(port), "hostkey": hostkey, "peer": peer,
            "when": time.strftime("%F %T")}
    write_private("paired.json", json.dumps(info, indent=1) + "\n")
    text = (REPO / "setup/yoga_session_prompt.txt").read_text(encoding="utf-8")
    for mark, value in (("__USER__", user), ("__HOST__", host), ("__PORT__", port), ("__WHEN__", info["when"]),
                        ("__STATE__", str(STATE)), ("__REPO__", str(REPO))):
        text = text.replace(mark, value)
    log(f"let in: {user}@{host} port {port}")
    return write_private("yoga-setup.md", text)


def session_env() -> dict[str, str]:
    """The door may have started at boot, before the desktop: take the
    display the user manager has now, so the session gets a window."""
    env = dict(os.environ)
    out = subprocess.run(["systemctl", "--user", "show-environment"], capture_output=True, text=True, check=False)
    for line in out.stdout.splitlines():
        key, _, value = line.partition("=")
        if key in ("DISPLAY", "XAUTHORITY", "WAYLAND_DISPLAY"):
            env[key] = value
    return env


def launch(prompt: Path) -> int:
    """Open the one Claude session in a systemd scope of its own (it outlives
    this service). $YOGA_DOOR_LAUNCH: another command (tests)."""
    custom = os.environ.get("YOGA_DOOR_LAUNCH")
    launcher = Path.home() / ".claude/scripts/cc_continue_launch.py"
    if custom:
        argv = [*shlex.split(custom), str(prompt), str(REPO)]
    elif launcher.is_file():  # a terminal window, else headless
        argv = [sys.executable, str(launcher), str(prompt), str(REPO)]
    else:
        claude = shutil.which("claude") or str(Path.home() / ".local/bin/claude")
        argv = [claude, "-p", f"Implement {prompt}"]
    if not custom and shutil.which("systemd-run"):
        argv = ["systemd-run", "--user", "--scope", "--quiet", "--collect",
                f"--unit=yoga-door-session-{int(time.time())}", "--", *argv]
    with open(STATE / "launch.log", "a", encoding="utf-8") as out:
        out.write(f"--- {time.strftime('%F %T')} {shlex.join(argv)}\n")
        out.flush()
        rc = subprocess.run(argv, stdout=out, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
                            cwd=REPO, env=session_env(), check=False).returncode
    log(f"session launcher: exit {rc}, see {STATE}/launch.log")
    return rc


def cmd_serve(args: argparse.Namespace) -> int:
    for name, why in (("paired.json", "a PC is paired already"), ("locked", "the door is locked")):
        if read(name):
            log(f"{why}: nothing to do (`yoga_door.py reset` opens it again)")
            return 0
    bind, allow = args.bind, args.allow
    if not bind:
        bind, net = lan()
        allow = allow or str(net)
    public_key(), code()
    server = DoorServer((bind, args.port), ipaddress.ip_network(allow or f"{bind}/32", strict=False), args.ssh_target)
    log(f"the door is open on {bind}:{args.port} for {server.allow}")
    server.serve_forever()
    server.server_close()
    return launch(STATE / "yoga-setup.md") if server.let_in else 0


def cmd_status(args: argparse.Namespace) -> int:
    info = paired()
    if info:
        print(f"paired with {info['user']}@{info['host']} port {info['port']} at {info['when']}; the door is closed")
    elif read("locked"):
        print("locked after too many wrong codes: `yoga_door.py reset`")
    else:
        print(f"open, {read('wrong') or 0} wrong codes so far. On the new PC:\n  {the_line(args.bind, args.port)}")
    return 0


def cmd_reset(args: argparse.Namespace) -> int:
    for name in ("paired.json", "known_hosts", "code", "wrong", "locked", "yoga-setup.md", "id_ed25519",
                 "id_ed25519.pub"):
        (STATE / name).unlink(missing_ok=True)
    public_key()
    subprocess.run(["systemctl", "--user", "restart", "yoga-door.service"], capture_output=True, check=False)
    print(f"a new code and a new key. On the new PC:\n  {the_line(args.bind, args.port)}")
    return 0


def ssh_argv(info: dict, flags: list[str], command: list[str]) -> list[str]:
    """ssh to the paired PC: the pinned host key or nothing."""
    opts = ("StrictHostKeyChecking=yes", f"UserKnownHostsFile={STATE / 'known_hosts'}", "GlobalKnownHostsFile=/dev/null",
            "BatchMode=yes", "IdentitiesOnly=yes", "IdentityAgent=none", "ConnectTimeout=15", "ServerAliveInterval=30")
    return ["ssh", "-F", "/dev/null", *(x for o in opts for x in ("-o", o)), "-i", str(STATE / "id_ed25519"),
            "-p", str(info["port"]), *flags, f"{info['user']}@{info['host']}", *command]


def cmd_ssh(args: argparse.Namespace) -> int:
    info = paired()
    if not info or not read("known_hosts"):
        print("yoga-door: no PC is paired: no pinned host to reach", file=sys.stderr)
        return 1
    command = args.command[1:] if args.command[:1] == ["--"] else args.command
    os.execvp("ssh", ssh_argv(info, ["-tt"] if args.tt else [], command))


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(description=(__doc__ or "").splitlines()[0])
    p.add_argument("--bind", help="listen here")
    p.add_argument("--port", type=int, default=PORT)
    sub = p.add_subparsers(dest="cmd", required=True)
    serve = sub.add_parser("serve")
    serve.add_argument("--allow", help="net that may knock")
    serve.add_argument("--ssh-target", default="", help="HOST:PORT (a test VM)")
    serve.set_defaults(fn=cmd_serve)
    sub.add_parser("line").set_defaults(fn=lambda a: print(the_line(a.bind, a.port)) or 0)
    sub.add_parser("status").set_defaults(fn=cmd_status)
    sub.add_parser("reset").set_defaults(fn=cmd_reset)
    ssh = sub.add_parser("ssh")
    ssh.add_argument("-tt", action="store_true")
    ssh.add_argument("command", nargs=argparse.REMAINDER)
    ssh.set_defaults(fn=cmd_ssh)
    args = p.parse_args(argv)
    return args.fn(args)


if __name__ == "__main__":
    sys.exit(main())
