"""The browser version's bridge to the real tools (runs in Pyodide).

The planning is the repo's own code: home-tidy's sweep and lint on a folder
tree rebuilt from the visitor's listing, pkgsync's merge and apply with a
runner that only records commands. Nothing here touches a real machine.
"""

from __future__ import annotations

import base64
import io
import json
import os
import shutil
import tempfile
import tomllib
import zipfile
from contextlib import suppress
from pathlib import Path

import _home_tidy_sweep
import pkgsync
from _home_tidy_check import format_report, run_check
from _home_tidy_manifest import load_manifest

MAX_LINES = 200_000
DAY = 86400
KINDS = {"d", "f", "l"}

DEFAULT_ROOT = {
    "allow": "src Downloads Documents media games archive inbox",
    "git_only": "src",
    "grace_minutes": 60,
    "max_megabytes": 1024,
    "max_entries": 500,
    "inbox_nag_days": 14,
}


def _words(value: object) -> list[str]:
    return str(value).replace(",", " ").split()


def _number(settings: dict, key: str) -> int:
    try:
        return max(0, int(settings.get(key, DEFAULT_ROOT[key])))
    except ValueError, TypeError:
        return int(DEFAULT_ROOT[key])


def manifest_toml(settings: dict) -> str:
    """A home-tidy.toml that the real home_tidy.py loads."""
    s = DEFAULT_ROOT | settings
    allow = list(dict.fromkeys([*_words(s["allow"]), "inbox"]))
    git_only = _words(s["git_only"])
    return (
        "# home-tidy manifest: what ~ may hold (bin/home_tidy.py).\n"
        "[root]\n"
        f"allow = {json.dumps(allow)}\n"
        f"git_only = {json.dumps(git_only)}\n\n"
        "[sweep]\n"
        f"grace_minutes = {_number(s, 'grace_minutes')}\n"
        f"max_entry_bytes = {_number(s, 'max_megabytes') * 1024 * 1024}\n"
        f"max_entry_count = {_number(s, 'max_entries')}\n"
        f"inbox_nag_days = {_number(s, 'inbox_nag_days')}\n\n"
        "[refs]\n"
    )


def sample_listing(now: float) -> str:
    """An invented home folder, dated relative to `now`."""
    rows = [
        ("d", 0, 90, "Downloads"),
        ("f", 48_000, 1, "Downloads/ticket.pdf"),
        ("d", 0, 30, "src"),
        ("d", 0, 2, "src/weather-cli"),
        ("d", 0, 2, "src/weather-cli/.git"),
        ("f", 900, 9, "src/weather-cli/notes.md"),
        ("d", 0, 12, "src/scratch"),
        ("d", 0, 40, "inbox"),
        ("f", 120_000, 35, "inbox/scan-0042.png"),
        ("f", 2_400_000, 3, "screenshot-old.png"),
        ("f", 5_200, 6, "todo.txt"),
        ("d", 0, 4, "weather-cli"),
        ("f", 1_100, 4, "weather-cli/notes.md"),
        ("d", 0, 20, "build"),
        ("d", 0, 20, "build/outputs"),
        ("d", 0, 8, "vm-images"),
        ("f", 6_400_000_000, 8, "vm-images/test.qcow2"),
        ("f", 700, 0, "draft.md"),
    ]
    out = []
    for kind, size, days, path in rows:
        mtime = now - days * DAY - (300 if not days else 0)
        out.append(f"{kind}\t{size}\t{int(mtime)}\t{path}")
    return "\n".join(out) + "\n"


def parse_listing(
    text: str, now: float
) -> tuple[dict[str, tuple[str, int, float]], int]:
    """{relative path: (kind, size, mtime)} and how many lines were unreadable.

    A line is `find`'s `type<TAB>size<TAB>mtime<TAB>path`, or a bare name
    (`name/` for a folder), which counts as an empty two-day-old entry.
    """
    found: dict[str, tuple[str, int, float]] = {}
    bad = 0
    for line in text.splitlines()[:MAX_LINES]:
        if not line.strip():
            continue
        fields = line.split("\t", 3)
        if len(fields) == 4 and fields[0] in KINDS:
            try:
                kind, size, mtime, path = (
                    fields[0],
                    int(fields[1]),
                    float(fields[2]),
                    fields[3],
                )
            except ValueError:
                bad += 1
                continue
        else:
            path = line.strip()
            kind, size, mtime = "d" if path.endswith("/") else "f", 0, now - 2 * DAY
        parts = [p for p in path.removeprefix("~/").split("/") if p not in ("", ".")]
        if (
            not parts
            or ".." in parts
            or "\0" in path
            or any(len(p.encode()) > 255 for p in parts)
        ):
            bad += 1
            continue
        found["/".join(parts)] = (kind, size, mtime)
    return found, bad


def _build_home(
    home: Path, entries: dict[str, tuple[str, int, float]]
) -> dict[str, int]:
    """Recreate the listing as empty files; returns {absolute path: size}."""
    sizes: dict[str, int] = {}
    stamps: list[tuple[Path, float]] = []
    parents = {p.rsplit("/", i)[0] for p in entries for i in range(1, p.count("/") + 1)}
    for rel, (kind, size, mtime) in sorted(entries.items()):
        path = home / rel
        if rel in parents:
            kind = "d"
        try:
            path.parent.mkdir(parents=True, exist_ok=True)
            if kind == "d":
                path.mkdir(exist_ok=True)
            elif kind == "l":
                path.symlink_to("/nonexistent")
            else:
                path.touch()
                sizes[str(path)] = size
        except OSError:
            continue
        stamps.append((path, mtime))
    for path, mtime in reversed(stamps):  # children first, so folders keep theirs
        # Pyodide cannot date a symlink itself, and refuses the whole call when
        # asked not to follow one: only ask that for a symlink.
        with suppress(OSError, NotImplementedError, ValueError, OverflowError):
            os.utime(path, (mtime, mtime), follow_symlinks=not path.is_symlink())
    return sizes


def _stats_from(sizes: dict[str, int]):
    """home-tidy's bounded_stats, with sizes taken from the listing."""

    def stats(path: Path, max_bytes: int, max_count: int) -> tuple[int, int, bool]:
        if not path.is_dir():
            size = sizes.get(str(path), 0)
            return size, 1, size > max_bytes
        total, count = 0, 0
        for dirpath, _dirs, files in os.walk(path):
            count += 1 + len(files)
            total += sum(sizes.get(os.path.join(dirpath, f), 0) for f in files)
            if total > max_bytes or count > max_count:
                return total, count, True
        return total, count, False

    return stats


def tidy(listing: str, settings: dict, now: float) -> dict:
    """What `home_tidy.py sweep --dry-run` and `check` say about this listing."""
    entries, bad = parse_listing(listing, now)
    work = Path(tempfile.mkdtemp())
    real_stats = _home_tidy_sweep.bounded_stats
    try:
        home = work / "home"
        home.mkdir()
        (work / "home-tidy.toml").write_text(manifest_toml(settings), encoding="utf-8")
        manifest = load_manifest(work / "home-tidy.toml", home)
        _home_tidy_sweep.bounded_stats = _stats_from(_build_home(home, entries))
        moves, skipped = _home_tidy_sweep.sweep(
            manifest, work / "state", now, dry_run=True
        )

        def short(path: str) -> str:
            return "~/" + str(Path(path).relative_to(home)) if path else ""

        report = format_report(run_check(manifest, now)).replace(str(home), "~")
        roots = {rel.split("/")[0] for rel in entries}
        return {
            "moves": [{"src": short(m.src), "dst": short(m.dst)} for m in moves],
            "skipped": skipped,
            "stays": sorted(n for n in roots if n in manifest.allow),
            "report": report,
            "count": len(entries),
            "bad": bad,
        }
    finally:
        _home_tidy_sweep.bounded_stats = real_stats
        shutil.rmtree(work, ignore_errors=True)


def _read_installed(name: str, text: str) -> dict[str, str]:
    """This PC's packages from pasted command output, via pkgsync's readers."""
    if name == "flatpak":
        return pkgsync.read_flatpak(text)
    if name == "pipx":
        # pkgsync reads unreadable output as "nothing installed": say so instead.
        try:
            json.loads(text)["venvs"]
        except (ValueError, KeyError, TypeError) as error:
            msg = "that is not the output of pipx list --json"
            raise ValueError(msg) from error
        return pkgsync.read_pipx(text)
    if name == "cargo":
        return pkgsync.read_cargo(text)
    # `pacman -Qqen`, or `pacman -Q` with its version column.
    return pkgsync.read_pacman(
        "\n".join(s.split()[0] for s in text.splitlines() if s.split())
    )


def _read_list(text: str) -> dict[str, str]:
    found = {}
    for row in pkgsync.lines(text):
        name, _, source = row.partition(" ")
        found[name] = source.strip()
    return found


def _list_text(specs: dict[str, str]) -> str:
    return pkgsync.HEADER + "".join(
        f"{n} {s}".rstrip() + "\n" for n, s in sorted(specs.items())
    )


def packages(
    name: str, installed: str, listed: str, patterns: str, last: dict | None
) -> dict:
    """One manager's `pkgsync.py sync`, as the commands it would run."""
    manager = next(m for m in pkgsync.MANAGERS if m.name == name)
    globs = pkgsync.lines(patterns)
    local = pkgsync.shared(_read_installed(name, installed), globs)
    wanted = _read_list(listed)
    plan = pkgsync.plan(local, wanted, last)
    commands: list[str] = []

    def record(cmd: list[str]) -> tuple[int, str]:
        if cmd != ["pacman", "-Qq"]:
            commands.append(" ".join(cmd).replace(os.path.expanduser("~"), "~"))
        return 0, ""

    pkgsync.apply(manager, plan, record, [])
    after = (set(local) | set(plan.install)) - set(plan.remove)
    return {
        "first": last is None,
        "local": len(local),
        "install": sorted(plan.install),
        "remove": plan.remove,
        "added": plan.added,
        "dropped": plan.dropped,
        "extra": sorted(set(local) - set(plan.listed)),
        "commands": commands,
        "list": _list_text(plan.listed),
        "state": {"local": sorted(after), "listed": sorted(plan.listed)},
    }


def bundle(options: dict, units: dict[str, str]) -> str:
    """A base64 zip: home-tidy.toml, the chosen units filled in, the lists."""
    repo = (
        str(options.get("repo") or "").strip().rstrip("/")
        or "%h/src/system-maintenance"
    )
    user = str(options.get("user") or "").strip() or "YOUR_USER"
    chosen = options.get("chosen", [])
    text = manifest_toml(options.get("settings", {}))
    tomllib.loads(text)
    out = io.BytesIO()
    steps = [
        f"1. Clone github.com/kuhyx/system-maintenance to {repo.replace('%h', '~')}.",
        "2. Copy home-tidy.toml over the one in that folder.",
    ]
    with zipfile.ZipFile(out, "w") as z:
        z.writestr("home-tidy.toml", text)
        for name in chosen:
            for suffix in ("service", "timer"):
                body = units[f"{name}.{suffix}"].replace("__REPO__", repo)
                z.writestr(f"systemd/{name}.{suffix}", body)
        for name, listed in options.get("lists", {}).items():
            z.writestr(f"packages/{name}.txt", listed)
        if "home-tidy" in chosen:
            steps.append(
                "- home-tidy: copy its two units to ~/.config/systemd/user/, then"
            )
            steps.append("  systemctl --user enable --now home-tidy.timer")
            steps.append(
                "  Try `python3 bin/home_tidy.py sweep --dry-run` first: the real sweep moves files."
            )
        if "pkgsync" in chosen:
            steps.append(
                "- pkgsync: use your own fork. Delete every list in packages/ first, then copy"
            )
            steps.append(
                "  yours in: a sync installs and removes packages, commits and pushes."
            )
            steps.append("  Copy its units to ~/.config/systemd/user/, then")
            steps.append("  systemctl --user enable --now pkgsync.timer")
        if "auto-system-update" in chosen:
            script = units["auto-system-update.sh"].replace("__ACTUAL_USER__", user)
            z.writestr("bin/auto-system-update.sh", script)
            steps.append(
                "- auto-system-update: it runs `pacman -Syuu --noconfirm` as root. As root:"
            )
            steps.append("  install -m755 bin/auto-system-update.sh /usr/local/bin/")
            steps.append("  cp systemd/auto-system-update.* /etc/systemd/system/")
            steps.append("  systemctl enable --now auto-system-update.timer")
        z.writestr("INSTALL.txt", "\n".join(steps) + "\n")
    return base64.b64encode(out.getvalue()).decode()


def call(name: str, args: str) -> str:
    """The page's one entry: JSON arguments in, JSON result out."""
    funcs = {
        "tidy": tidy,
        "packages": packages,
        "bundle": bundle,
        "sample": sample_listing,
        "toml": manifest_toml,
    }
    return json.dumps(funcs[name](*json.loads(args)))
