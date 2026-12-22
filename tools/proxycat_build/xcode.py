"""xcodebuild wrappers for iOS and macOS builds."""

from __future__ import annotations

import ctypes
import errno
import os
import plistlib
import tempfile
from pathlib import Path
from xml.parsers.expat import ExpatError

from . import project
from .config import (
    BUILD_DIR,
    DEFAULT_CONFIGURATION,
    DEFAULT_DEVICE_DESTINATION,
    DEFAULT_SCHEME,
    DEFAULT_SIM_DESTINATION,
    ROOT,
    XCODEPROJ_PATH,
    BuildError,
)
from .process import require, run

_PREVIEW_SETTINGS = (
    "CODE_SIGN_IDENTITY=-",
    "CODE_SIGN_ENTITLEMENTS=",
    "PROXYCAT_MAC_BUNDLE_ID_SUFFIX=.Preview",
    "PROXYCAT_VPN_ENABLED=NO",
)


def _configuration(value: str | None) -> str:
    return value or os.environ.get("CONFIGURATION") or DEFAULT_CONFIGURATION


def _invoke(action: str, *options: str, scheme: str) -> None:
    xcodebuild = require("xcodebuild", hint="install Xcode and run xcode-select --install")
    run(
        [
            xcodebuild,
            "-project", XCODEPROJ_PATH.name,
            "-scheme", scheme,
            *options,
            action,
        ],
        cwd=ROOT,
    )


def _build(*options: str, scheme: str, configuration: str, team: str | None) -> None:
    project.generate(team=team)
    _invoke("build", "-configuration", configuration, *options, scheme=scheme)


def build_ios(
    *,
    simulator: bool,
    configuration: str | None = None,
    scheme: str | None = None,
    destination: str | None = None,
    team: str | None = None,
    derived_data: Path | None = None,
) -> None:
    if simulator:
        destination = destination or os.environ.get("SIM_DESTINATION") or DEFAULT_SIM_DESTINATION
        options = [
            "-sdk", "iphonesimulator",
            "-destination", destination,
            "CODE_SIGN_IDENTITY=",
            "CODE_SIGNING_REQUIRED=NO",
            "CODE_SIGNING_ALLOWED=NO",
        ]
    else:
        team = team or os.environ.get("XCODE_DEVELOPMENT_TEAM")
        if not team:
            raise BuildError(
                "XCODE_DEVELOPMENT_TEAM is required for a device build\n"
                "  usage: python3 build.py build device --team ABCDE12345",
                exit_code=2,
            )
        destination = (
            destination or os.environ.get("DEVICE_DESTINATION") or DEFAULT_DEVICE_DESTINATION
        )
        options = ["-destination", destination]
    if derived_data:
        options.extend(["-derivedDataPath", str(derived_data)])
    _build(
        *options,
        team=team,
        scheme=scheme or os.environ.get("SCHEME") or DEFAULT_SCHEME,
        configuration=_configuration(configuration),
    )


def archive_unsigned_ios(archive: Path, derived_data: Path) -> None:
    """Archive a Release device app for later signing, without provisioning access."""
    project.generate(team="")
    _invoke(
        "archive", "-configuration", "Release",
        "-destination", DEFAULT_DEVICE_DESTINATION,
        "-derivedDataPath", str(derived_data), "-archivePath", str(archive),
        "DEVELOPMENT_TEAM=", "CODE_SIGN_IDENTITY=",
        "CODE_SIGNING_REQUIRED=NO", "CODE_SIGNING_ALLOWED=NO",
        scheme=DEFAULT_SCHEME,
    )


def build_macos(
    *,
    configuration: str | None = None,
    team: str | None = None,
    adhoc: bool = False,
    unsigned: bool = False,
    derived_data: Path | None = None,
) -> Path:
    resolved_team = "" if adhoc or unsigned else team or os.environ.get("XCODE_DEVELOPMENT_TEAM", "")
    configuration = _configuration(configuration)
    if unsigned:
        signing = ("-parallel-testing-enabled", "NO", "CODE_SIGNING_ALLOWED=NO")
        folder = "macos-unsigned"
    elif resolved_team:
        signing = ()
        folder = "macos-signed"
    else:
        signing = _PREVIEW_SETTINGS
        folder = "macos"
        print("==> ad hoc macOS build (desktop UI only, no VPN entitlements)", flush=True)
    derived_data = derived_data or BUILD_DIR / folder
    _build(
        "-destination", "generic/platform=macOS",
        "-derivedDataPath", str(derived_data),
        *signing,
        team=resolved_team,
        scheme=DEFAULT_SCHEME,
        configuration=configuration,
    )
    app = derived_data / "Build" / "Products" / configuration / "ProxyCat.app"
    print(f"==> {app}", flush=True)
    return app


def test(
    *,
    simulator: bool,
    ui: bool,
    only: list[str] | None = None,
    destination: str | None = None,
    derived_data: Path | None = None,
    result_bundle: Path | None = None,
) -> None:
    if simulator:
        udid = os.environ.get("SIMULATOR_UDID")
        if not destination:
            destination = (
                f"platform=iOS Simulator,id={udid}" if udid else os.environ.get("SIM_DESTINATION")
            )
        if not destination or destination.startswith("generic/"):
            raise BuildError("test sim requires --destination or SIMULATOR_UDID", exit_code=2)
    else:
        destination = "platform=macOS"

    options = ["-destination", destination, "-parallel-testing-enabled", "NO"]
    if only:
        target = "PcatUITests" if ui else "LibraryTests"
        options.extend(f"-only-testing:{target}/{name}" for name in only)
    elif ui:
        options.append("-only-testing:PcatUITests")
    if derived_data:
        options.extend(["-derivedDataPath", str(derived_data)])
    if result_bundle:
        options.extend(["-resultBundlePath", str(result_bundle)])
    # The standalone macOS UI runner needs an ad hoc signature on Apple Silicon.
    signing = _PREVIEW_SETTINGS if ui and not simulator else ("CODE_SIGNING_ALLOWED=NO",)
    _invoke("test", *options, *signing, scheme=DEFAULT_SCHEME if ui else "Library")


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
