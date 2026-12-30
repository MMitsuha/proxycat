"""Application and embedded meow-rs version discovery."""

from __future__ import annotations

import os
import re
from collections.abc import Mapping
from pathlib import Path

from .config import (
    MEOW_DIR,
    ROOT,
    VERSION_FILE,
    BuildError,
)
from .process import capture, git_capture

DEFAULT_MARKETING_VERSION = "0.1.0"
DEFAULT_BUILD_NUMBER = "1"


def _env(env: Mapping[str, str] | None) -> Mapping[str, str]:
    return os.environ if env is None else env


def marketing_version(root: Path = ROOT, env: Mapping[str, str] | None = None) -> str:
    if override := _env(env).get("PROXYCAT_MARKETING_VERSION", "").strip():
        return override
    try:
        return (root / VERSION_FILE.name).read_text(encoding="utf-8").strip() or DEFAULT_MARKETING_VERSION
    except OSError:
        return DEFAULT_MARKETING_VERSION


def build_number(root: Path = ROOT, env: Mapping[str, str] | None = None) -> str:
    if override := _env(env).get("PROXYCAT_BUILD_NUMBER", "").strip():
        return override
    try:
        return capture(["git", "rev-list", "--count", "HEAD"], cwd=root) or DEFAULT_BUILD_NUMBER
    except BuildError:
        return DEFAULT_BUILD_NUMBER


def project_env(
    *,
    team: str | None = None,
    root: Path = ROOT,
    env: Mapping[str, str] | None = None,
) -> dict[str, str]:
    """Environment for xcodegen; project.yml interpolates these values."""
    result = dict(_env(env))
    result["PROXYCAT_MARKETING_VERSION"] = marketing_version(root, env)
    result["PROXYCAT_BUILD_NUMBER"] = build_number(root, env)
    result["XCODE_DEVELOPMENT_TEAM"] = (
        team if team is not None else result.get("XCODE_DEVELOPMENT_TEAM", "")
    )
    return result


def print_version() -> dict:
    env = project_env()
    try:
        describe = capture(["git", "describe", "--tags", "--always", "--dirty"], cwd=ROOT)
        revision = git_capture(MEOW_DIR, "rev-parse", "HEAD") if (MEOW_DIR / ".git").exists() else None
    except BuildError:
        describe = revision = None
    core = meow_version() if revision else None
    print(f"MARKETING_VERSION  {env['PROXYCAT_MARKETING_VERSION']}")
    print(f"BUILD_NUMBER       {env['PROXYCAT_BUILD_NUMBER']}")
    print(f"GIT_DESCRIBE       {describe or 'unknown'}")
    print(f"MEOW_VERSION       {core or 'unknown'}")
    print(f"MEOW_COMMIT        {revision or 'uninitialized'}")
    print(f"DEVELOPMENT_TEAM   {env['XCODE_DEVELOPMENT_TEAM'] or '<unset>'}")
    return {
        "version": env["PROXYCAT_MARKETING_VERSION"],
        "build_number": env["PROXYCAT_BUILD_NUMBER"],
        "git_describe": describe,
        "meow_version": core,
        "meow_commit": revision,
        "team": env["XCODE_DEVELOPMENT_TEAM"] or None,
    }


def meow_version(directory: Path = MEOW_DIR) -> str:
    # Match the workspace.package value used by libmeow/build.rs on Python 3.10 too.
    manifest = (directory / "Cargo.toml").read_text(encoding="utf-8")
    section = manifest.partition("[workspace.package]")[2].split("[", 1)[0]
    match = re.search(r'^version\s*=\s*"([^"]+)"', section, re.MULTILINE)
    if not match:
        raise BuildError("missing meow-rs workspace package version")
    return match[1]
