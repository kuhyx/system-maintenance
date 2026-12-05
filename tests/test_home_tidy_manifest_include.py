"""The manifest's top-level `include`: sections split across files."""

from __future__ import annotations

from pathlib import Path

import pytest
from home_tidy_fixture import MANIFEST

from _home_tidy_manifest import load_manifest


def test_include_merges_sections(tmp_path: Path) -> None:
    head, rest = MANIFEST.split("[map]", 1)
    mapping, tail = rest.split("[[hook]]", 1)
    (tmp_path / "home-tidy.toml").write_text('include = ["map.toml"]\n' + head + "[[hook]]" + tail)
    (tmp_path / "map.toml").write_text("[map]" + mapping)
    split = load_manifest(tmp_path / "home-tidy.toml", tmp_path)
    (tmp_path / "whole.toml").write_text(MANIFEST)
    whole = load_manifest(tmp_path / "whole.toml", tmp_path)
    assert split.mapping == whole.mapping
    assert split.aliases == whole.aliases
    assert split.mapping
    assert split.raw == whole.raw  # `include` itself is not part of the manifest


def test_include_refuses_a_section_defined_twice(tmp_path: Path) -> None:
    (tmp_path / "home-tidy.toml").write_text('include = ["dup.toml"]\n' + MANIFEST)
    (tmp_path / "dup.toml").write_text('[root]\nallow = ["src"]\n')
    with pytest.raises(ValueError, match="redefines root"):
        load_manifest(tmp_path / "home-tidy.toml", tmp_path)
