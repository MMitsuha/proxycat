"""VERSION and CHANGELOG.md parsing and validation."""

from __future__ import annotations

import re
from dataclasses import dataclass
from datetime import date
from pathlib import Path

from .config import ROOT, BuildError

_NUMBER = r"(?:0|[1-9][0-9]*)"
_VERSION = rf"{_NUMBER}\.{_NUMBER}\.{_NUMBER}"
UNRELEASED = "未发布"
GROUPS = ("新增", "变更", "修复", "移除")


@dataclass(frozen=True)
class Section:
    start: int
    end: int
    day: date | None
    body: str


def parse_version(value: str) -> tuple[int, ...]:
    if not re.fullmatch(_VERSION, value):
        raise BuildError(f"expected a version in X.Y.Z form, got {value!r}", exit_code=2)
    return tuple(map(int, value.split(".")))


def read_file(path: Path) -> str:
    if path.is_symlink() or not path.is_file():
        raise BuildError(f"expected a regular file: {path}")
    try:
        # Keep historical changelog bytes, including CRLF and trailing spaces.
        return path.read_bytes().decode("utf-8")
    except (OSError, UnicodeError) as error:
        raise BuildError(f"cannot read {path}: {error}") from error


def read_version(root: Path | None = None) -> str:
    value = read_file((ROOT if root is None else root) / "VERSION").strip()
    parse_version(value)
    return value


def parse_sections(text: str) -> dict[str, Section]:
    headings = list(re.finditer(r"^##[ \t]+([^\r\n]+)", text, re.MULTILINE))
    result = {}
    for index, heading in enumerate(headings):
        title = heading[1].strip()
        if title in (UNRELEASED, f"[{UNRELEASED}]"):
            version, day = UNRELEASED, None
        else:
            match = re.fullmatch(rf"\[({_VERSION})\] - ([0-9]{{4}}-[0-9]{{2}}-[0-9]{{2}})", title)
            if not match:
                raise BuildError(f"invalid CHANGELOG.md heading: {title}")
            version = match[1]
            try:
                day = date.fromisoformat(match[2])
            except ValueError as error:
                raise BuildError(f"invalid CHANGELOG.md date: {title}") from error
        if version in result:
            raise BuildError(f"duplicate CHANGELOG.md section: {version}")
        end = headings[index + 1].start() if index + 1 < len(headings) else len(text)
        result[version] = Section(heading.start(), end, day, text[heading.end():end].strip())
    if next(iter(result), None) != UNRELEASED:
        raise BuildError("CHANGELOG.md must start with a ## [未发布] section")
    return result


def notes(version: str | None = None, *, root: Path | None = None) -> str:
    """Return a single changelog body without its heading or adjacent releases."""
    base = ROOT if root is None else root
    sections = parse_sections(read_file(base / "CHANGELOG.md"))
    key = UNRELEASED if version is None else version
    if key not in sections:
        raise BuildError(f"no CHANGELOG.md section for {key}")
    return sections[key].body


def validate_notes(body: str) -> None:
    groups = re.split(r"^###[ \t]+([^\r\n]+)", body, flags=re.MULTILINE)
    if groups[0].strip() or len(groups) == 1 or re.search(r"^#{1,2}(?:\s|$)", body, re.MULTILINE):
        raise BuildError("release notes must contain ### 新增 / 变更 / 修复 / 移除 groups")
    seen = set()
    for name, entries in zip(groups[1::2], groups[2::2]):
        name = name.strip()
        if name not in GROUPS or name in seen:
            raise BuildError(f"unexpected or duplicate release notes group: {name}")
        if not re.search(r"^-\s+\S", entries, re.MULTILINE):
            raise BuildError(f"missing release notes in group: {name}")
        seen.add(name)
