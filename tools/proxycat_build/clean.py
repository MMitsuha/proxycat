"""Generated-artifact cleanup."""

from __future__ import annotations

from .config import BUILD_DIR, LIBMEOW_DIR, XCFRAMEWORK_PATH, XCODEPROJ_PATH, BuildError, remove_path

TARGETS = ("all", "build", "project", "core")


def clean(target: str = "all", *, rust_cache: bool = False) -> None:
    paths = {"build": BUILD_DIR, "project": XCODEPROJ_PATH, "core": XCFRAMEWORK_PATH}
    if target not in TARGETS:
        raise BuildError(f"unknown clean target: {target!r}", exit_code=2)
    selected = list(paths.values()) if target == "all" else [paths[target]]
    if rust_cache:
        selected.append(LIBMEOW_DIR / "target")
    for path in selected:
        try:
            if remove_path(path):
                print(f"✓ removed {path}")
        except OSError as error:
            raise BuildError(f"could not remove {path}: {error}") from error
