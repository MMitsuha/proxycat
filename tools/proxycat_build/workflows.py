"""Build steps that span the Rust wrapper, Xcode project, and app bundle."""

from __future__ import annotations

import os
import sys
from pathlib import Path

from . import assets, meow, project, xcode
from .config import LIBMEOW_DIR, ROOT, BuildError
from .process import require, run


def setup(
    *,
    target: str = "all",
    fetch_assets: bool = False,
    team: str | None = None,
) -> None:
    meow.initialize()
    if fetch_assets:
        assets.fetch()
    meow.build(target=target)
    project.generate(team=team, recreate=True)


def build_macos(
    *,
    configuration: str | None,
    team: str | None,
    adhoc: bool,
    unsigned: bool,
    derived_data: Path | None,
    install: bool,
    launch: bool,
) -> Path:
    if unsigned and (install or launch):
        raise BuildError("--unsigned cannot be used with --install or --run", exit_code=2)
    if install:
        if configuration and configuration != "Release":
            raise BuildError("build macos --install requires the Release configuration", exit_code=2)
        configuration = "Release"

    if not meow.has_macos_slice():
        meow.initialize()
        meow.build(target="macos")

    app = xcode.build_macos(
        configuration=configuration, team=team, adhoc=adhoc,
        unsigned=unsigned, derived_data=derived_data,
    )
    if install:
        app = xcode.install_macos_app(app)
    if launch:
        xcode.open_macos_app(app)
    return app


def test_python() -> None:
    run(
        [sys.executable, "-m", "unittest", "discover", "-s", "tools/tests", "-t", ".", "-v"],
        cwd=ROOT,
    )


def test_rust() -> None:
    meow.verify_pin()
    run([require("cargo"), "test", "--locked"], cwd=LIBMEOW_DIR)


def test_snapshots(*, device: str | None, derived_data: Path | None) -> None:
    env = dict(os.environ)
    if derived_data:
        env["PROXYCAT_SNAPSHOT_DERIVED_DATA"] = str(derived_data)
    command = [str(ROOT / "tools/snapshots.sh")]
    device = device or env.get("SIMULATOR_UDID")
    if device:
        command.append(device)
    run(command, cwd=ROOT, env=env)
