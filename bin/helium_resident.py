#!/usr/bin/env python3
"""Keep Helium running with no window, so that a click opens one in ~50 ms.

A cold start took 1.2-7.5 s (2026-12-30). A Helium that already runs opens a
window in ~50 ms, and its first window brings back the tabs of last time.

This program starts Helium hidden when none runs. While Helium has no window
it also restarts it after an update of Helium, of its flags or of an
extension: a hidden browser would else run the old version for days.
A new block list counts too: a site that was open keeps its connection, and
loaded 330 s after its block (2026-12-30). A Helium that ends drops it.
It never ends a Helium that has a window. systemd/helium-resident.service
runs it; bin/browser-preexec-wrapper.sh asks the running Helium for a window.
"""

from __future__ import annotations

import json
import os
import select
import signal
import subprocess
import tempfile
import time
from pathlib import Path

CONFIG = Path(os.environ.get("XDG_CONFIG_HOME") or Path.home() / ".config")
PROFILE = CONFIG / "net.imput.helium"
FLAGS = CONFIG / "helium-browser-flags.conf"
BINARY = "/opt/helium-browser-bin/helium"
LAUNCHER = "/usr/local/bin/helium-browser"
HOSTS = Path("/etc/hosts")
PACMAN_LOCK = Path("/var/lib/pacman/db.lck")
# Both flags are needed, and background_mode in Local State too (measured:
# with any one of the three missing, Helium ends when it has no window).
HIDDEN = ["--no-startup-window", "--keep-alive-for-test"]
EVERY = 15  # seconds between two looks
EARLY_DEATH = 60  # a Helium that ended sooner than this is not started at once


def running_pid(profile: Path = PROFILE, binary: str = BINARY) -> int | None:
    """The main process of the Helium that holds PROFILE."""
    try:
        pid = int(os.readlink(profile / "SingletonLock").rsplit("-", 1)[1])
        exe = os.readlink(f"/proc/{pid}/exe")
    except (OSError, ValueError, IndexError):
        return None
    return pid if exe.removesuffix(" (deleted)") == binary else None


def started_at(profile: Path = PROFILE) -> float:
    """Helium makes this link when it starts, and removes it when it ends."""
    return (profile / "SingletonLock").lstat().st_mtime


def extension_files(flags: Path = FLAGS) -> list[Path]:
    """The folder and the manifest of each extension that FLAGS loads."""
    try:
        lines = flags.read_text().splitlines()
    except OSError:
        return []
    dirs = [d for line in lines if line.startswith("--load-extension=")
            for d in line.split("=", 1)[1].split(",") if d]
    return [p for d in dirs for p in (Path(d), Path(d) / "manifest.json")]


def is_stale(pid: int, flags: Path = FLAGS, profile: Path = PROFILE) -> bool:
    """Whether Helium, its flags, an extension or the block list changed since PID started."""
    if os.readlink(f"/proc/{pid}/exe").endswith(" (deleted)"):
        return True
    since = started_at(profile)
    # mtime: the guard of the file sets its flags again, which moves the ctime.
    if HOSTS.exists() and HOSTS.stat().st_mtime > since:
        return True
    for path in [flags, *extension_files(flags)]:
        try:
            # lstat: LeechBlock's folder is a link that moves to the new
            # version. ctime: pacman gives a new file its old build time. A
            # plain folder changes for many reasons, so there the manifest counts.
            if (path.is_symlink() or path.is_file()) and path.lstat().st_ctime > since:
                return True
        except OSError:
            continue
    return False


def downloads(pid: int) -> bool:
    for fd in Path(f"/proc/{pid}/fd").iterdir():
        try:
            if os.readlink(fd).endswith(".crdownload"):
                return True
        except OSError:
            continue
    return False


def desktop_env() -> dict[str, str] | None:
    """The environment of the i3 of the login, as for a click in dmenu."""
    out = subprocess.run(["systemctl", "--user", "show-environment"],
                         capture_output=True, text=True, check=False).stdout
    display = dict(ln.split("=", 1) for ln in out.splitlines() if "=" in ln).get("DISPLAY")
    pids = subprocess.run(["pgrep", "-u", str(os.getuid()), "-x", "i3"],
                          capture_output=True, text=True, check=False).stdout.split()
    for pid in pids:
        try:
            raw = Path(f"/proc/{pid}/environ").read_bytes()
        except OSError:
            continue
        env = dict(os.fsdecode(kv).split("=", 1) for kv in raw.split(b"\0") if b"=" in kv)
        # Tests run an i3 of their own on another display.
        if display and env.get("DISPLAY") == display:
            return env
    return None


def count_windows(tree: dict) -> int:
    own = str((tree.get("window_properties") or {}).get("class", "")).lower().startswith("helium")
    return own + sum(count_windows(n) for n in tree.get("nodes", []) + tree.get("floating_nodes", []))


def window_count(env: dict[str, str]) -> int | None:
    """How many windows Helium has, also on hidden workspaces; None: not known."""
    env = {k: v for k, v in env.items() if k != "I3SOCK"}
    try:
        out = subprocess.run(["i3-msg", "-t", "get_tree"], env=env, capture_output=True,
                             text=True, check=True, timeout=10).stdout
        return count_windows(json.loads(out))
    except (OSError, ValueError, subprocess.SubprocessError):
        return None


def set_value(path: Path, group: str, key: str, value: object) -> None:
    """Set one value in a JSON file of the profile; Helium must not run."""
    try:
        data = json.loads(path.read_text()) if path.exists() else {}
    except ValueError:
        return  # Damaged: Helium has its own way to deal with that.
    if data.setdefault(group, {}).get(key) == value:
        return
    data[group][key] = value
    fd, new = tempfile.mkstemp(dir=path.parent)
    with os.fdopen(fd, "w") as f:
        json.dump(data, f, separators=(",", ":"))
    os.replace(new, path)


def prepare(profile: Path = PROFILE) -> None:
    set_value(profile / "Local State", "background_mode", "enabled", True)
    # After a crash or a power cut the first window would be empty, with the
    # tabs of last time lost. "Normal" makes Helium open them again.
    set_value(profile / "Default" / "Preferences", "profile", "exit_type", "Normal")


def start(env: dict[str, str]) -> subprocess.Popen[bytes]:
    prepare()
    print("start Helium with no window", flush=True)
    return subprocess.Popen([LAUNCHER, *HIDDEN], env=env, cwd=Path.home(), stdin=subprocess.DEVNULL,
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)


def wait_for_end(pid: int, seconds: float) -> bool:
    """Whether PID ended within SECONDS."""
    try:
        fd = os.pidfd_open(pid)
    except ProcessLookupError:
        return True
    try:
        return bool(select.select([fd], [], [], seconds)[0])
    finally:
        os.close(fd)


def end_if_stale(pid: int) -> None:
    if not is_stale(pid) or PACMAN_LOCK.exists() or downloads(pid):
        return
    env = desktop_env()
    # The count comes last: a window that opens now must be seen.
    if env is None or window_count(env) != 0:
        return
    print("Helium, its flags, an extension or the block list changed: restart it, it has no window", flush=True)
    os.kill(pid, signal.SIGTERM)
    wait_for_end(pid, 20)


def main() -> None:
    child: subprocess.Popen[bytes] | None = None
    born = -float("inf")
    while True:
        if child is not None and child.poll() is not None:
            child = None
        pid = running_pid()
        if pid is not None:
            try:
                end_if_stale(pid)
            except (FileNotFoundError, ProcessLookupError):
                continue  # It ended while we looked at it.
            wait_for_end(pid, EVERY)
            continue
        env = desktop_env()
        # No window count means that i3 does not answer: no desktop to show it on.
        if env is not None and child is None and window_count(env) is not None \
                and not PACMAN_LOCK.exists() and time.monotonic() - born > EARLY_DEATH:
            born = time.monotonic()
            child = start(env)
        time.sleep(2)


if __name__ == "__main__":
    main()
