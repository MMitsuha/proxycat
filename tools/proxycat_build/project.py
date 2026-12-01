"""xcodegen project generation."""

from __future__ import annotations

import fcntl
import os
import shutil
import tempfile
from collections.abc import Iterator
from contextlib import contextmanager, nullcontext
from pathlib import Path

from .config import DEFAULT_XCODEGEN, ROOT, XCODEPROJ_PATH
from .process import require, run
from .versions import project_env


@contextmanager
def _fresh_project(bundle: Path) -> Iterator[None]:
    # Generate in the final directory so XcodeGen's relative source paths stay valid.
    with tempfile.TemporaryDirectory(dir=bundle.parent) as tmp:
        previous = Path(tmp) / "previous.xcodeproj"
        if bundle.exists():
            bundle.rename(previous)
        try:
            for settings in (
                "xcuserdata",
                "xcshareddata/xcdebugger",
                "project.xcworkspace/xcuserdata",
                "project.xcworkspace/xcshareddata",
            ):
                if (previous / settings).is_dir():
                    shutil.copytree(previous / settings, bundle / settings, symlinks=True)
            yield
        except BaseException:
            if bundle.exists():
                bundle.rename(Path(tmp) / "incomplete.xcodeproj")
            if previous.exists():
                previous.rename(bundle)
            raise


def generate(*extra_args: str, team: str | None = None, recreate: bool = False) -> None:
    xcodegen_value = os.environ.get("XCODEGEN", DEFAULT_XCODEGEN)
    xcodegen = require(xcodegen_value, hint="install with: brew install xcodegen")

    env = project_env(team=team)
    marketing = env["PROXYCAT_MARKETING_VERSION"]
    build = env["PROXYCAT_BUILD_NUMBER"]
    development_team = env["XCODE_DEVELOPMENT_TEAM"]

    print(f"==> xcodegen (v{marketing} build {build})", flush=True)
    if development_team:
        print(f"==> development team {development_team}", flush=True)
    else:
        print(
            "==> development team unset "
            "(set XCODE_DEVELOPMENT_TEAM to auto-fill signing)",
            flush=True,
        )

    args = [xcodegen, "generate", *extra_args]
    # Serialize build.py callers while a project bundle is being replaced.
    with (ROOT / "project.yml").open("rb") as spec:
        fcntl.flock(spec, fcntl.LOCK_EX)
        with _fresh_project(XCODEPROJ_PATH) if recreate else nullcontext():
            run(args, cwd=ROOT, env=env)
