"""The state of the one-account services: how to copy it out and put it back."""

from __future__ import annotations

import hashlib
import json
import shutil
import sqlite3
import subprocess
import time
from dataclasses import dataclass
from pathlib import Path

import _failover_todoimpl as todoimpl
from _failover_net import run

KEEP_BEFORE = 3
SQLITE = (".db", ".sqlite3")
TUTOR_LOCAL = ("backups", "server.log", "device_id", "*.lock")
# The tutor's rows are signed with a key of one PC. This file carries those that
# were valid there, and the other PC signs them again (tutor/signed_state.py).
SIGNED = "signed.json"


@dataclass(frozen=True)
class Part:
    """One piece of state: (name in the blob, path under the home folder)."""

    name: str
    paths: tuple[tuple[str, str], ...]
    skip: tuple[str, ...] = ()


PARTS = (
    Part("tutor", (("tutor", ".local/share/tutor"),), TUTOR_LOCAL),
    Part(
        "signal",
        (
            ("data", "services/signal-api/data"),
            ("avatars", "services/signal-api/avatars"),
            ("jsonrpc2.yml", "services/signal-api/jsonrpc2.yml"),
            ("signal_bot.sqlite3", "src/signal-bot/signal_bot.sqlite3"),
        ),
    ),
    Part(
        "signalpack",
        (
            ("bot", ".local/share/signal-bot"),
            ("stickers", "services/signal-api/stickers"),
        ),
    ),
    Part("todoimpl", (("runs", ".cache/todoImplementer"),)),
)


def _copy_file(source: Path, target: Path) -> None:
    """Copy one file; a database gets copied whole while its service writes."""
    target.parent.mkdir(parents=True, exist_ok=True)
    if source.suffix not in SQLITE:
        shutil.copy2(source, target)
        return
    old = sqlite3.connect(f"file:{source}?mode=ro", uri=True, timeout=30)
    new = sqlite3.connect(target)
    try:
        old.backup(new)
        new.execute("pragma journal_mode=delete")
    finally:
        new.close()
        old.close()


def _skipped(rel: Path, skip: tuple[str, ...]) -> bool:
    return rel.name.endswith(("-wal", "-shm")) or any(
        Path(rel.parts[0]).match(s) for s in skip
    )


def _signed_state(action: str, file: Path, home: Path) -> None:
    """Have the tutor write its valid rows to ``file``, or sign those in it.

    A failure is said and no more. Without the rows the locks of the other PC do
    not count what kuhy learned here, and that must not stop a hand-over.
    """
    repo = home / ".local/lib/tutor-live/current"
    program = repo / "scripts/tutor_program.sh"
    if not program.exists():
        return
    words = [str(program), "signed-state", action, str(file)]
    try:
        subprocess.run(
            words, cwd=repo, check=True, capture_output=True, text=True, timeout=60
        )
    except (OSError, subprocess.SubprocessError) as error:
        why = getattr(error, "stderr", "") or error
        print(f"tutor: could not {action} the signed rows: {why}", flush=True)


def gather(part: Part, home: Path, out: Path, me: str) -> str:
    """Copy a part to the empty folder ``out``; return a hash of its content."""
    if part.name == "tutor":
        out.mkdir(parents=True, exist_ok=True)
        _signed_state("export", out / SIGNED, home)
    for name, rel in part.paths:
        source = home / rel
        if part.name == "todoimpl":
            todoimpl.export(source, out / name, me)
        elif source.is_file():
            _copy_file(source, out / name)
        else:
            for file in sorted(p for p in source.rglob("*") if p.is_file()):
                inner = file.relative_to(source)
                if not _skipped(inner, part.skip):
                    _copy_file(file, out / name / inner)
    digest = hashlib.sha256()
    for file in sorted(p for p in out.rglob("*") if p.is_file()):
        digest.update(f"{file.relative_to(out)}\0{file.stat().st_size}\0".encode())
        digest.update(file.read_bytes())
    return digest.hexdigest()[:12]


def _keep_before(part: Part, home: Path, before: Path) -> None:
    """Keep what is about to be overwritten: the last few copies per part."""
    folder = before / f"{part.name}-{time.strftime('%Y%m%d-%H%M%S')}"
    gather(part, home, folder, "this PC")
    for old in sorted(before.glob(f"{part.name}-*"))[:-KEEP_BEFORE]:
        shutil.rmtree(old)


def put_back(
    part: Part, incoming: Path, home: Path, before: Path, *, final: bool
) -> None:
    """Replace the local state of a part. Its services must be stopped."""
    _keep_before(part, home, before)
    if part.name == "signal" and not final:
        forget_sessions(incoming / "data")
    for name, rel in part.paths:
        source, target = incoming / name, home / rel
        if not source.exists():
            continue
        target.parent.mkdir(parents=True, exist_ok=True)
        if part.name == "todoimpl":
            todoimpl.absorb(source, target)
        elif source.is_file():
            for tail in ("-wal", "-shm"):
                Path(f"{target}{tail}").unlink(missing_ok=True)
            shutil.copy2(source, target)
        else:
            target.mkdir(parents=True, exist_ok=True)
            skip = [f"--exclude=/{pattern}" for pattern in part.skip]
            run(
                "rsync",
                "-a",
                "--checksum",
                "--delete",
                *skip,
                f"{source}/",
                f"{target}/",
            )
    if (incoming / SIGNED).exists():
        _signed_state("absorb", incoming / SIGNED, home)


def forget_sessions(data: Path) -> None:
    """Drop the message keys of a copy that is older than what was sent.

    The PC that held the account went off without a last copy. It may have used
    keys after this one, and a key used twice makes the messages of the bot
    unreadable. Without sessions signal-cli makes new ones.
    """
    for account in json.loads((data / "accounts.json").read_text())["accounts"]:
        database = data / f"{account['path']}.d" / "account.db"
        if not database.is_file():
            continue
        info = json.loads((data / account["path"]).read_text())
        own = (info.get("aciAccountData") or {}).get("serviceId")
        with sqlite3.connect(database) as base:
            base.execute("delete from session")
            base.execute("delete from sender_key_shared")
            base.execute("delete from sender_key where address = ?", (own,))
        base.close()
