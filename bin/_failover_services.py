"""Start and stop the one-account services of this PC."""

from __future__ import annotations

import os
import re
import subprocess
from dataclasses import dataclass
from pathlib import Path

from _failover_net import run

CONTAINER = "signal-api"
SIGNAL_UNITS = (
    "signal-bot.service",
    "signal-jsonrpc-rebind.service",
    "signal-api-watchdog.timer",
)
OTHER_UNITS = ("todoimpl-tmux.service", "todoimplementer.service", "tutor.service")
# Its terminals are cards of this PC. The main PC never ends them: it gets the
# services back within minutes, and a card would lose its work.
TERMINALS = "todoimpl-tmux.service"
# The tutor of the other PC, brought to the tutor's port here. Only the PC that
# steps in has it (setup/failover_install.sh).
PEER = "tutor-peer.service"


def _user(*args: str) -> None:
    run("systemctl", "--user", *args, timeout=60)


def _peer(verb: str) -> None:
    """Start or stop the way to the other PC's tutor, on the PC that has one."""
    if (Path.home() / ".config/systemd/user" / PEER).exists():
        _user(verb, PEER)


@dataclass
class Services:
    """The units and the container. ``marker`` is what lets the units start."""

    marker: Path
    env_file: Path
    main: bool

    def running(self) -> bool:
        """Return whether this PC was told to run them."""
        return self.marker.exists()

    def start(self) -> None:
        """Let the units start, and start all but signal-cli and its bot."""
        self.marker.parent.mkdir(parents=True, exist_ok=True)
        self.marker.touch()
        _peer("stop")  # it holds the port of tutor.service
        _user("start", *OTHER_UNITS)

    def start_signal(self) -> None:
        """Start signal-cli, tell the bot its address, start the bot. Safe to repeat."""
        run("docker", "update", "--restart=no", CONTAINER)
        run("docker", "start", CONTAINER)
        form = "{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}"
        self._point_bot_at(run("docker", "inspect", CONTAINER, "--format", form))
        _user("start", *SIGNAL_UNITS)

    def _point_bot_at(self, address: str) -> None:
        """Docker hands out addresses in the order of the starts."""
        text = self.env_file.read_text()
        new = re.sub(
            r"(?m)^JSONRPC_ADDRESS=[^:\n]*", f"JSONRPC_ADDRESS={address}", text
        )
        if address and new != text:
            fresh = self.env_file.with_name(".env.failover")
            fresh.touch(mode=0o600)
            fresh.write_text(new)
            fresh.replace(self.env_file)
            _user("try-restart", SIGNAL_UNITS[0])

    def stop_signal(self) -> None:
        """Stop the bot, then signal-cli."""
        _user("stop", *SIGNAL_UNITS)
        if self._container_up():
            run("docker", "stop", "-t", "20", CONTAINER)

    def stop(self) -> None:
        """Stop everything and keep it from starting again."""
        self.marker.unlink(missing_ok=True)
        self.stop_signal()
        _user("stop", *(u for u in OTHER_UNITS if not (self.main and u == TERMINALS)))
        _peer("start")

    def _container_up(self) -> bool:
        asked = ["docker", "inspect", CONTAINER, "--format", "{{.State.Running}}"]
        done = subprocess.run(
            asked, capture_output=True, text=True, timeout=60, check=False
        )
        return done.stdout.strip() == "true"

    def keep_off(self) -> None:
        """Stop what something else started while the other PC runs them."""
        if self.running() or self._container_up():
            self.stop()


def restarting(unit: str = "failover.service") -> bool:
    """Return whether systemd stops this unit only to start it again."""
    jobs = subprocess.run(
        ["systemctl", "list-jobs", "--no-legend", "--plain"],
        capture_output=True, text=True, timeout=20, check=False,
    )  # fmt: skip
    return any(
        line.split()[1:3] == [unit, "restart"] for line in jobs.stdout.splitlines()
    )


def runtime_dir() -> Path:
    """Return the folder that is empty after each boot."""
    return Path(os.environ.get("XDG_RUNTIME_DIR") or f"/run/user/{os.getuid()}")
