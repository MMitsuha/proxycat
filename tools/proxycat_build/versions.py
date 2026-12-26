"""Version discovery and ldflags assembly."""

from __future__ import annotations

import os
from collections.abc import Mapping
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path

from .config import (
    BUILD_TAGS,
    MIHOMO_DIR,
    ROOT,
    VERSION_FILE,
    BuildError,
)
from .process import capture, git_capture, git_succeeds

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
    except BuildError:
        describe = None
    print(f"MARKETING_VERSION  {env['PROXYCAT_MARKETING_VERSION']}")
    print(f"BUILD_NUMBER       {env['PROXYCAT_BUILD_NUMBER']}")
    print(f"GIT_DESCRIBE       {describe or 'unknown'}")
    print(f"DEVELOPMENT_TEAM   {env['XCODE_DEVELOPMENT_TEAM'] or '<unset>'}")
    return {
        "version": env["PROXYCAT_MARKETING_VERSION"],
        "build_number": env["PROXYCAT_BUILD_NUMBER"],
        "git_describe": describe,
        "team": env["XCODE_DEVELOPMENT_TEAM"] or None,
    }


def _git_short(directory: Path, length: int) -> str | None:
    return git_capture(directory, "rev-parse", f"--short={length}", "HEAD")


def resolve_mihomo_version(mihomo_dir: Path = MIHOMO_DIR) -> str:
    short = _git_short(mihomo_dir, 7)
    if short is None:
        return "unknown"

    exact = git_capture(mihomo_dir, "describe", "--tags", "--exact-match", "HEAD")
    if exact:
        return exact
    if git_succeeds(mihomo_dir, "merge-base", "--is-ancestor", "HEAD", "origin/Meta"):
        return f"meta-{short}"
    if git_succeeds(mihomo_dir, "merge-base", "--is-ancestor", "HEAD", "origin/Alpha"):
        return f"alpha-{short}"
    return git_capture(mihomo_dir, "describe", "--tags", "--always") or short


def compose_ldflags(
    *, version: str, build_time: str, wrapper_tag: str, mihomo_commit: str, wrapper_commit: str,
) -> str:
    values = {
        "github.com/metacubex/mihomo/constant.Version": version,
        "github.com/metacubex/mihomo/constant.BuildTime": build_time,
        "github.com/proxycat/libmihomo.wrapperBuildTime": build_time,
        "github.com/proxycat/libmihomo.wrapperBuildTag": wrapper_tag,
        "github.com/proxycat/libmihomo.mihomoCommit": mihomo_commit,
        "github.com/proxycat/libmihomo.wrapperCommit": wrapper_commit,
    }
    return " ".join(["-s", "-w", *(f"-X '{key}={val}'" for key, val in values.items())])


@dataclass(frozen=True, slots=True)
class MihomoBuildInfo:
    version: str
    mihomo_commit: str
    wrapper_commit: str
    build_time: str
    build_tags: str
    wrapper_tag: str
    ldflags: str


def mihomo_build_info(
    *,
    obfuscated: bool,
    root: Path = ROOT,
    mihomo_dir: Path = MIHOMO_DIR,
    build_tags: str = BUILD_TAGS,
    build_time: str | None = None,
) -> MihomoBuildInfo:
    stamp = build_time or datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    version = resolve_mihomo_version(mihomo_dir)
    mihomo_commit = _git_short(mihomo_dir, 12) or "unknown"
    wrapper_commit = _git_short(root, 12) or "unknown"
    wrapper_tag = build_tags + (" +public" if obfuscated else "")
    return MihomoBuildInfo(
        version=version,
        mihomo_commit=mihomo_commit,
        wrapper_commit=wrapper_commit,
        build_time=stamp,
        build_tags=build_tags,
        wrapper_tag=wrapper_tag,
        ldflags=compose_ldflags(
            version=version,
            build_time=stamp,
            wrapper_tag=wrapper_tag,
            mihomo_commit=mihomo_commit,
            wrapper_commit=wrapper_commit,
        ),
    )
