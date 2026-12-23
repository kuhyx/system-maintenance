"""pkgsync gives each build that yay starts every core of the PC."""

from __future__ import annotations

import pkgsync
import pytest


def test_a_build_uses_every_core_unless_makeflags_is_set(monkeypatch: pytest.MonkeyPatch) -> None:
    """makepkg.conf leaves MAKEFLAGS unset, so each AUR build that yay started
    ran on one core (EliteBook, 2026-12-23: 140 builds, one job each)."""
    show = ["sh", "-c", 'printf %s "$MAKEFLAGS"']
    monkeypatch.delenv("MAKEFLAGS", raising=False)
    monkeypatch.setattr(pkgsync, "build_jobs", lambda: 3)
    assert pkgsync.run(show) == (0, "-j3")
    monkeypatch.setenv("MAKEFLAGS", "-j1")  # the owner's own choice stays
    assert pkgsync.run(show) == (0, "-j1")


@pytest.mark.parametrize(("cores", "ram_gb", "jobs"), [(16, 30, 15), (4, 8, 4), (4, 4, 2), (2, 1, 1), (None, 8, 1)])
def test_build_jobs_are_the_cores_with_two_gb_of_ram_each(
    monkeypatch: pytest.MonkeyPatch, cores: int | None, ram_gb: int, jobs: int
) -> None:
    sizes = {"SC_PHYS_PAGES": ram_gb * 2**18, "SC_PAGE_SIZE": 4096}
    monkeypatch.setattr(pkgsync.os, "cpu_count", lambda: cores)
    monkeypatch.setattr(pkgsync.os, "sysconf", sizes.__getitem__)
    assert pkgsync.build_jobs() == jobs
