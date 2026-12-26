"""Generated-artifact cleanup."""

from __future__ import annotations

from .config import BUILD_DIR, LIBMIHOMO_DIR, XCFRAMEWORK_PATH, XCODEPROJ_PATH, BuildError, remove_path
from .process import require, run

TARGETS = ("all", "build", "project", "core")


def clean(target: str = "all", *, go_cache: bool = False) -> None:
    paths = {"build": BUILD_DIR, "project": XCODEPROJ_PATH, "core": XCFRAMEWORK_PATH}
    if target not in TARGETS:
        raise BuildError(f"unknown clean target: {target!r}", exit_code=2)
    go = require("go") if go_cache else None
    selected = paths.values() if target == "all" else (paths[target],)
    for path in selected:
        try:
            if remove_path(path):
                print(f"✓ removed {path}")
        except OSError as error:
            raise BuildError(f"could not remove {path}: {error}") from error

    if go:
        run([go, "clean", "-cache"], cwd=LIBMIHOMO_DIR)
