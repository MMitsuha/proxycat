"""Read-only checks for the build toolchain and generated products."""

from __future__ import annotations

import sys
from dataclasses import dataclass
from pathlib import Path

from . import mihomo
from .config import GEO_DIR, GEO_FILES, ROOT, UI_DIR, XCODEPROJ_PATH, BuildError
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
        detail = str(error) if required else "optional, not found"
        if name in ("gomobile", "gobind"):
            detail += " (run: python3 build.py core tools)"
        return Check(name, False, detail, required)


def _product(name: str, present: bool, detail: str | Path, command: str) -> Check:
    message = str(detail) if present else f"missing (run: python3 build.py {command})"
    return Check(name, present, message)


def _nonempty(path: Path) -> bool:
    try:
        return path.is_file() and path.stat().st_size > 0
    except OSError:
        return False


def doctor() -> int:
    slices = mihomo.available_slices()
    project_exists = (XCODEPROJ_PATH / "project.pbxproj").is_file()
    geo_complete = all(_nonempty(GEO_DIR / local) for _, local in GEO_FILES)
    checks = [
        Check("python3", True, sys.executable),
        *(_tool(name) for name in ("go", "git", "xcodegen", "xcodebuild", "gomobile", "gobind")),
        _tool("garble", required=False),
        _tool("uv", required=False),
        _product("mihomo submodule", mihomo.is_initialized(), mihomo.MIHOMO_DIR, "core init"),
        _product("Libmihomo.xcframework", bool(slices), ", ".join(sorted(slices)), "core build"),
        _product("Xcode project", project_exists, XCODEPROJ_PATH, "project"),
        _product("geo assets", geo_complete, GEO_DIR, "assets fetch geo"),
        _product("external UI", _nonempty(UI_DIR / "index.html"), UI_DIR, "assets fetch ui"),
    ]

    print(f"ProxyCat build doctor ({sys.platform}, Python {sys.version.split()[0]})")
    print(f"repo: {ROOT}")
    failures = 0
    for check in checks:
        if check.present:
            marker = "✓"
        elif check.required:
            marker = "✗"
            failures += 1
        else:
            marker = "·"
        print(f"  {marker} {check.name:<22} {check.detail}")

    if failures:
        print(f"\n{failures} required prerequisite(s) missing.")
        return 1
    print("\nAll required build tools look good.")
    return 0
