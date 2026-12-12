"""xcodebuild wrappers for iOS and macOS builds."""

from __future__ import annotations

import ctypes
import errno
import os
import plistlib
import tempfile
from pathlib import Path
from xml.parsers.expat import ExpatError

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


def install_macos_app(app: Path, applications: Path = Path("/Applications")) -> Path:
    # Route by the actual product, including implicit ad hoc builds without a team.
    try:
        with (app / "Contents/Info.plist").open("rb") as plist:
            identifier = plistlib.load(plist)["CFBundleIdentifier"]
    except (OSError, plistlib.InvalidFileException, ExpatError, KeyError, TypeError) as error:
        raise BuildError(f"could not identify {app}: {error}") from error
    if identifier == "io.proxycat.Pcat.Preview":
        destination = applications / "ProxyCat Preview.app"
    elif identifier == "io.proxycat.Pcat":
        destination = applications / "ProxyCat.app"
    else:
        raise BuildError(f"unexpected app identifier: {identifier}")
    try:
        with tempfile.TemporaryDirectory(dir=applications, prefix=".ProxyCat-") as temp:
            staged = Path(temp) / app.name
            run(["/usr/bin/ditto", app, staged])
            try:
                staged.rename(destination)
            except OSError as error:
                if error.errno not in (errno.EEXIST, errno.ENOTEMPTY):
                    raise
                # Swap complete bundles atomically. The old copy is now in temp.
                rename_swap = 0x00000002  # RENAME_SWAP in Darwin's sys/stdio.h
                renamex_np = ctypes.CDLL(None, use_errno=True).renamex_np
                renamex_np.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
                if renamex_np(os.fsencode(staged), os.fsencode(destination), rename_swap) != 0:
                    raise OSError(os.strerror(ctypes.get_errno()))
    except OSError as error:
        raise BuildError(f"could not install {destination}: {error}") from error
    print(f"==> Installed {destination}", flush=True)
    return destination


def open_macos_app(app: Path) -> None:
    run(["/usr/bin/open", str(app)], cwd=ROOT)
