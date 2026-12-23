"""repack_installed.py: an installed package becomes a package file again."""

from __future__ import annotations

import shutil
import subprocess
from pathlib import Path

import pytest
import repack_installed

DESC = """%NAME%
hail

%VERSION%
2:0.4.0-1

%BASE%
hail

%ARCH%
x86_64

%SIZE%
5

%REASON%
1

%DEPENDS%
sdl2
gtk3>=3.2

%XDATA%
pkgtype=pkg

"""
FILES = "%FILES%\nusr/\nusr/bin/\nusr/bin/hail\n\n%BACKUP%\netc/hail.conf\tabc\n\n"


def make_pc(tmp_path: Path) -> tuple[Path, Path]:
    """A PC with hail, and with hail-extra, whose name starts the same."""
    database, root = tmp_path / "db", tmp_path / "root"
    for name in ("hail-extra-1-1", "hail-2:0.4.0-1"):
        (database / name).mkdir(parents=True)
    (database / "hail-2:0.4.0-1" / "desc").write_text(DESC)
    (database / "hail-2:0.4.0-1" / "files").write_text(FILES)
    (database / "hail-2:0.4.0-1" / "install").write_text("post_install() { :; }\n")
    (root / "usr/bin").mkdir(parents=True)
    (root / "usr/bin/hail").write_text("hello")
    (root / "usr/bin/other").write_text("of another package")
    return database, root


@pytest.mark.skipif(not shutil.which("bsdtar"), reason="needs bsdtar")
def test_the_file_holds_the_package_and_nothing_else(tmp_path: Path) -> None:
    database, root = make_pc(tmp_path)
    made = repack_installed.repack("hail", tmp_path, database, root)
    assert made.name == "hail-2.0.4.0-1-x86_64.pkg.tar.zst"
    names = subprocess.run(["bsdtar", "-tf", made], capture_output=True, text=True, check=True).stdout.split()
    assert sorted(names) == [".INSTALL", ".PKGINFO", "usr/", "usr/bin/", "usr/bin/hail"]
    info = subprocess.run(["bsdtar", "-xOf", made, ".PKGINFO"], capture_output=True, text=True, check=True).stdout
    assert "pkgname = hail\n" in info
    assert "pkgver = 2:0.4.0-1\n" in info
    assert "depend = sdl2\ndepend = gtk3>=3.2\n" in info
    assert "backup = etc/hail.conf\n" in info
    assert "REASON" not in info


def test_a_package_that_is_not_here_ends_the_run(tmp_path: Path) -> None:
    database, root = make_pc(tmp_path)
    with pytest.raises(SystemExit, match="snow is not installed"):
        repack_installed.repack("snow", tmp_path, database, root)
