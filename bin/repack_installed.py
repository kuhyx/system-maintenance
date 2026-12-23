#!/usr/bin/env python3
"""Make package files again out of packages that are installed here.

The AUR list (packages/aur.txt) has names that no PC can build any more: the
PKGBUILD is broken, its source is gone, or the package was made here and never
was on the AUR. The main PC still has them, from an old build whose package
file is long cleaned away. This puts the installed files and pacman's own
record of them back into a package file, so that another PC with the same
libraries installs it like any other.

Usage: bin/repack_installed.py <folder> <package>...
Then:  copy the files over and run  sudo pacman -U <files>  on the other PC.

A file of the package that was changed here since goes along as it is now; the
run names it, so that a config with something private in it is seen.
"""

from __future__ import annotations

import subprocess
import sys
import tempfile
from pathlib import Path

LOCAL_DB = Path("/var/lib/pacman/local")
ROOT = Path("/")
# How the record of an installed package names a field, and the package file.
FIELDS = {
    "NAME": "pkgname",
    "BASE": "pkgbase",
    "XDATA": "xdata",
    "VERSION": "pkgver",
    "DESC": "pkgdesc",
    "URL": "url",
    "BUILDDATE": "builddate",
    "PACKAGER": "packager",
    "SIZE": "size",
    "ARCH": "arch",
    "LICENSE": "license",
    "REPLACES": "replaces",
    "GROUPS": "group",
    "CONFLICTS": "conflict",
    "PROVIDES": "provides",
    "DEPENDS": "depend",
    "OPTDEPENDS": "optdepend",
}

Record = dict[str, list[str]]


def read_record(text: str) -> Record:
    """{field: its lines} of a desc or files file of pacman's local database."""
    record: Record = {}
    for block in text.split("\n\n"):
        head, *lines = block.strip("\n").split("\n")
        if head.startswith("%") and head.endswith("%"):
            record[head.strip("%")] = [line for line in lines if line]
    return record


def pkginfo(desc: Record, files: Record) -> str:
    """The text of .PKGINFO, as makepkg writes it."""
    lines = [f"{key} = {value}" for field, key in FIELDS.items() for value in desc.get(field, [])]
    lines += [f"backup = {line.split(chr(9))[0]}" for line in files.get("BACKUP", [])]
    return "\n".join(lines) + "\n"


def find_record(name: str, database: Path) -> Path:
    """The folder of an installed package: its name is <name>-<version>-<release>."""
    for folder in database.glob(f"{name}-*"):
        if folder.name.rsplit("-", 2)[0] == name:
            return folder
    raise SystemExit(f"repack: {name} is not installed here")


def changed_files(name: str) -> list[str]:
    """What pacman says is not as the package had it (a missing file ends the run later)."""
    out = subprocess.run(["pacman", "-Qkk", name], capture_output=True, text=True, check=False)
    return [line for line in (out.stdout + out.stderr).splitlines() if "mismatch" in line]


def repack(name: str, folder: Path, database: Path = LOCAL_DB, root: Path = ROOT) -> Path:
    """Write <folder>/<name>-<version>-<arch>.pkg.tar.zst and return its path."""
    source = find_record(name, database)
    desc = read_record((source / "desc").read_text())
    files = read_record((source / "files").read_text())
    target = folder.resolve() / f"{name}-{desc['VERSION'][0].replace(':', '.')}-{desc['ARCH'][0]}.pkg.tar.zst"
    with tempfile.TemporaryDirectory() as scratch:
        meta = Path(scratch)
        (meta / ".PKGINFO").write_text(pkginfo(desc, files))
        for ours, theirs in ((".MTREE", "mtree"), (".INSTALL", "install")):
            if (source / theirs).exists():
                (meta / ours).write_bytes((source / theirs).read_bytes())
        own = sorted(path.name for path in meta.glob(".[A-Z]*"))
        # A line "-C" in the list makes bsdtar go to the folder on the next line.
        names = ["-C", scratch, *own, "-C", str(root), *files.get("FILES", [])]
        (meta / "list").write_text("\n".join(names) + "\n")
        subprocess.run(
            ["bsdtar", "--zstd", "-cnf", str(target), "--uid", "0", "--gid", "0", "-T", str(meta / "list")],
            check=True,
        )
    return target


def main(argv: list[str]) -> int:
    """Repack each named package and print the path of its file."""
    if len(argv) < 2:
        print(__doc__, file=sys.stderr)
        return 2
    folder = Path(argv[0])
    folder.mkdir(parents=True, exist_ok=True)
    for name in argv[1:]:
        for line in changed_files(name):
            print(f"repack: not as it was packed: {line}", file=sys.stderr)
        print(repack(name, folder))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
