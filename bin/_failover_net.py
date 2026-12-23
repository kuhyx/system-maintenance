"""The record in the Realtime Database, and the encrypted files on GitHub.

Only the standard library and command-line tools: a Python update that loses a
pip package must not keep the services of the main PC from starting.
"""

from __future__ import annotations

import email.utils
import json
import subprocess
import time
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

from _failover_lease import Lease

HTTP_PRECONDITION_FAILED = 412
TIMEOUT_S = 20
REPO = "kuhyx/failover-state"
RELEASE = "state"
KEEP_BLOBS = 3
CIPHER = "openssl enc -aes-256-cbc -pbkdf2 -iter 600000 -md sha256"


class LostRaceError(Exception):
    """The other PC changed the record between the read and the write."""


@dataclass
class Record:
    """Reads and writes the one lease record, each write only on what was read."""

    config: Path
    session: Path
    path: str = "failover/v1"
    now: int = 0  # the server's time at the last read, ms
    _etag: str = "null_etag"
    _token: str = field(default="", repr=False)
    _expires: float = 0.0

    def _settings(self) -> dict[str, str]:
        return json.loads(self.config.read_text())

    def _id_token(self) -> str:
        if time.time() < self._expires:
            return self._token
        refresh = json.loads(self.session.read_text())["refresh_token"]
        form = urllib.parse.urlencode(
            {"grant_type": "refresh_token", "refresh_token": refresh}
        )
        url = f"https://securetoken.googleapis.com/v1/token?key={self._settings()['apiKey']}"
        with urllib.request.urlopen(url, form.encode(), timeout=TIMEOUT_S) as answer:
            body = json.load(answer)
        self._token = body["id_token"]
        self._expires = time.time() + int(body["expires_in"]) - 300
        return self._token

    def _call(
        self, method: str, headers: dict[str, str], body: object = None
    ) -> tuple[Any, Any]:
        base = self._settings()["databaseUrl"].rstrip("/")
        url = f"{base}/{self.path}.json?" + urllib.parse.urlencode(
            {"auth": self._id_token()}
        )
        data = None if body is None else json.dumps(body).encode()
        request = urllib.request.Request(url, data, headers, method=method)
        with urllib.request.urlopen(request, timeout=TIMEOUT_S) as answer:
            return json.load(answer), answer.headers

    def read(self) -> Lease:
        """Return the record as it is now."""
        raw, headers = self._call("GET", {"X-Firebase-ETag": "true"})
        self._etag = headers["ETag"]
        self.now = int(
            email.utils.parsedate_to_datetime(headers["Date"]).timestamp() * 1000
        )
        return Lease.of(raw)

    def write(self, lease: Lease, *, beat: bool = True) -> Lease:
        """Write ``lease``, or raise LostRaceError. ``beat``: this PC holds it now."""
        body = dict(lease.__dict__)
        if beat:
            body["beat"] = {".sv": "timestamp"}
        try:
            self._call("PUT", {"if-match": self._etag}, body)
        except urllib.error.HTTPError as error:
            if error.code == HTTP_PRECONDITION_FAILED:
                raise LostRaceError from error
            raise
        return self.read()


def offline(error: Exception) -> bool:
    """Return whether nothing answered at all, not even with a refusal."""
    if isinstance(error, urllib.error.HTTPError):
        return False
    return isinstance(error, (urllib.error.URLError, TimeoutError, ConnectionError))


def run(*command: str, timeout: float = 120) -> str:
    """Run a command, return what it printed, raise when it fails."""
    done = subprocess.run(
        command, check=True, capture_output=True, text=True, timeout=timeout
    )
    return done.stdout.strip()


def shell(script: str, *args: str, timeout: float = 120) -> str:
    """Run a bash pipe that fails when any part of it does."""
    return run(
        "bash", "-c", f"set -euo pipefail; {script}", "failover", *args, timeout=timeout
    )


def seal(folder: Path, blob: Path, key: Path) -> None:
    """Pack a folder into one encrypted file."""
    shell(
        f'tar --sort=name -C "$1" -cf - . | zstd -q -6 | {CIPHER} -pass "file:$3" -out "$2"',
        str(folder), str(blob), str(key),
    )  # fmt: skip


def unseal(blob: Path, folder: Path, key: Path) -> None:
    """Unpack what ``seal`` made."""
    shell(
        f'{CIPHER} -d -pass "file:$3" -in "$1" | zstd -q -d | tar -C "$2" -xf -',
        str(blob), str(folder), str(key),
    )  # fmt: skip


def upload(blob: Path) -> None:
    """Put a file on GitHub and drop all but the newest few of the same part."""
    run(
        "gh",
        "release",
        "upload",
        RELEASE,
        str(blob),
        "-R",
        REPO,
        "--clobber",
        timeout=150,
    )
    listed = json.loads(
        run("gh", "release", "view", RELEASE, "-R", REPO, "--json", "assets")
    )
    part = blob.name.rsplit("-", 1)[0]
    same = [a for a in listed["assets"] if a["name"].rsplit("-", 1)[0] == part]
    same.sort(key=lambda asset: asset["createdAt"], reverse=True)
    for old in same[KEEP_BLOBS:]:
        run("gh", "release", "delete-asset", RELEASE, old["name"], "-R", REPO, "-y")


def download(name: str, blob: Path) -> None:
    """Fetch one file from GitHub."""
    run(
        "gh", "release", "download", RELEASE, "-R", REPO,
        "-p", name, "-O", str(blob), "--clobber", timeout=150,
    )  # fmt: skip
