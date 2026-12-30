"""Read-only checks for the build toolchain and generated products."""

from __future__ import annotations

import sys
from dataclasses import dataclass
from pathlib import Path

from . import meow
from .config import GEO_DIR, GEO_FILES, ROOT, UI_DIR, XCODEPROJ_PATH, BuildError, nonempty_file
from .process import require


@dataclass(frozen=True, slots=True)
class Check:
    name: str
    present: bool
    detail: str
    required: bool = False


def _tool(name: str, *, required: bool = True) -> Check:
    try:
        return Check(name, True, require(name), required)
    except BuildError as error:
        return Check(name, False, str(error) if required else "optional, not found", required)


def _product(name: str, present: bool, detail: str | Path, command: str) -> Check:
    message = str(detail) if present else f"missing (run: python3 build.py {command})"
    return Check(name, present, message)


def _rust_targets(target: str) -> Check:
    try:
        installed = meow.installed_targets()
    except BuildError as error:
        return Check("Rust targets", False, str(error), True)
    requested = meow.triples(target)
    missing = sorted(set(requested) - installed)
    detail = (f"missing {', '.join(missing)} (run: python3 build.py core tools --target {target})"
              if missing else ", ".join(requested))
    return Check("Rust targets", not missing, detail, True)


def _submodule() -> Check:
    try:
        return Check("meow-rs submodule", True, meow.verify_pin(), True)
    except BuildError as error:
        return Check("meow-rs submodule", False, str(error), True)


def doctor(*, target: str = "all") -> int:
    slices = meow.available_slices()
    missing = sorted(set(meow.BUILD_TARGETS[target]) - slices)
    detail = ", ".join(sorted(slices)) or "missing"
    if missing:
        detail += f" (run: python3 build.py core build --target {target})"
    project_exists = (XCODEPROJ_PATH / "project.pbxproj").is_file()
    geo_complete = all(nonempty_file(GEO_DIR / local) for _, local in GEO_FILES)
    checks = [
        Check("python3", True, sys.executable),
        *(_tool(name) for name in ("git", "cargo", "rustc", "rustup", "cmake", "xcrun", "xcodegen", "xcodebuild")),
        _tool("rustfmt", required=False),
        _tool("uv", required=False),
        _rust_targets(target),
        _submodule(),
        Check("MeowCore.xcframework", not missing, detail),
        _product("Xcode project", project_exists, XCODEPROJ_PATH, "project"),
        _product("geo assets", geo_complete, GEO_DIR, "assets fetch geo"),
        _product("external UI", nonempty_file(UI_DIR / "index.html"), UI_DIR, "assets fetch ui"),
    ]

    print(f"ProxyCat build doctor ({sys.platform}, Python {sys.version.split()[0]})")
    print(f"repo: {ROOT}")
    for check in checks:
        marker = "✓" if check.present else "✗" if check.required else "·"
        print(f"  {marker} {check.name:<22} {check.detail}")

    failures = sum(1 for check in checks if check.required and not check.present)
    if failures:
        print(f"\n{failures} required prerequisite(s) missing.")
        return 1
    print("\nAll required build tools look good.")
    return 0
