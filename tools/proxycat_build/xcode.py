"""xcodebuild wrappers for iOS and macOS builds."""

from __future__ import annotations

import os
from pathlib import Path

from .config import (
    BUILD_DIR,
    DEFAULT_CONFIGURATION,
    DEFAULT_DEVICE_DESTINATION,
    DEFAULT_SCHEME,
    DEFAULT_SIM_DESTINATION,
    DEFAULT_XCODEBUILD,
    ROOT,
    XCODEPROJ_PATH,
    BuildError,
)
from .process import require, run
from . import project


def _configuration(value: str | None) -> str:
    return value or os.environ.get("CONFIGURATION") or DEFAULT_CONFIGURATION


def _scheme(value: str | None) -> str:
    return value or os.environ.get("SCHEME") or DEFAULT_SCHEME


def _xcodebuild() -> str:
    return require(
        os.environ.get("XCODEBUILD", DEFAULT_XCODEBUILD),
        hint="install Xcode and run xcode-select --install",
    )


def _build(*options: str, scheme: str, configuration: str) -> None:
    run(
        [
            _xcodebuild(),
            "-project", XCODEPROJ_PATH.name,
            "-scheme", scheme,
            "-configuration", configuration,
            *options,
            "build",
        ],
        cwd=ROOT,
    )


def build_device(
    *,
    configuration: str | None = None,
    scheme: str | None = None,
    destination: str | None = None,
    team: str | None = None,
) -> None:
    resolved_team = team or os.environ.get("XCODE_DEVELOPMENT_TEAM", "")
    if not resolved_team:
        raise BuildError(
            "XCODE_DEVELOPMENT_TEAM is required for a device build\n"
            "  usage: python3 build.py build --team ABCDE12345",
            exit_code=2,
        )

    project.generate(team=resolved_team)
    destination = (
        destination or os.environ.get("DEVICE_DESTINATION") or DEFAULT_DEVICE_DESTINATION
    )
    _build(
        "-destination", destination,
        scheme=_scheme(scheme),
        configuration=_configuration(configuration),
    )


def build_simulator(
    *,
    configuration: str | None = None,
    scheme: str | None = None,
    destination: str | None = None,
) -> None:
    project.generate()
    destination = (
        destination or os.environ.get("SIM_DESTINATION") or DEFAULT_SIM_DESTINATION
    )
    _build(
        "-sdk", "iphonesimulator",
        "-destination", destination,
        "CODE_SIGN_IDENTITY=",
        "CODE_SIGNING_REQUIRED=NO",
        "CODE_SIGNING_ALLOWED=NO",
        scheme=_scheme(scheme),
        configuration=_configuration(configuration),
    )


def build_macos(
    *, configuration: str | None = None, team: str | None = None, adhoc: bool = False
) -> Path:
    resolved_team = "" if adhoc else team or os.environ.get("XCODE_DEVELOPMENT_TEAM", "")
    project.generate(team=resolved_team)
    configuration = _configuration(configuration)
    if resolved_team:
        signing = []
        derived_data = BUILD_DIR / "macos-signed"
    else:
        signing = [
            "CODE_SIGN_IDENTITY=-",
            "CODE_SIGN_ENTITLEMENTS=",
            "PROXYCAT_MAC_BUNDLE_ID_SUFFIX=.Preview",
            "PROXYCAT_VPN_ENABLED=NO",
        ]
        derived_data = BUILD_DIR / "macos"
        print("==> ad hoc macOS build (desktop UI only, no VPN entitlements)", flush=True)
    _build(
        "-destination", "generic/platform=macOS",
        "-derivedDataPath", str(derived_data),
        *signing,
        scheme=DEFAULT_SCHEME,
        configuration=configuration,
    )
    app = derived_data / "Build" / "Products" / configuration / "ProxyCat.app"
    print(f"==> {app}", flush=True)
    return app


def open_macos_app(app: Path) -> None:
    run(["/usr/bin/open", str(app)], cwd=ROOT)
