"""Local app launches, device discovery, unified logs and UI test screenshots."""

from __future__ import annotations

import json
import os
import plistlib
import re
import tempfile
from pathlib import Path
from xml.parsers.expat import ExpatError

from . import workflows, xcode
from .config import BUILD_DIR, DEFAULT_CONFIGURATION, DEFAULT_SCHEME, BuildError
from .output import display
from .process import run

_SCREENSHOT_TESTS = (
    "ProfileNodesUITests/testOptionControlsLeaveSpaceForRemoval",
    "MitmProfileConfigUITests/testBatchPortsAndRuleOrderSurviveReopening",
)
_PROCESSES = {"app": "ProxyCat", "extension": "PcatExtension"}


def _simulators() -> list[dict]:
    listing = run(["xcrun", "simctl", "list", "--json", "devices", "available"], capture=True)
    try:
        return [
            {"platform": "sim", "udid": item["udid"], "name": item["name"],
             "os": "iOS " + runtime.split(".iOS-")[-1].replace("-", "."), "state": item["state"]}
            for runtime, items in json.loads(listing.stdout)["devices"].items()
            if ".iOS-" in runtime
            for item in items if item.get("isAvailable", True)
        ]
    except (ValueError, KeyError, TypeError, AttributeError) as error:
        raise BuildError(f"invalid simctl device list: {error}") from error


def _phones() -> list[dict]:
    # Xcode 26 requires a file for machine-readable devicectl output. The
    # top-level identifier is a CoreDevice ID, not the UDID for xcodebuild.
    result = []
    try:
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "devices.json"
            run(["xcrun", "devicectl", "list", "devices", "--json-output", path], capture=True)
            devices = json.loads(path.read_text(encoding="utf-8"))["result"]["devices"]
        for item in devices:
            hardware = item.get("hardwareProperties", {})
            connection = item.get("connectionProperties", {})
            device = item.get("deviceProperties", {})
            if (hardware.get("platform") != "iOS" or hardware.get("reality") != "physical"
                    or not hardware.get("udid") or connection.get("pairingState") != "paired"
                    or connection.get("tunnelState") not in ("connected", "disconnected")):
                continue
            result.append({
                "platform": "device", "udid": hardware["udid"], "name": device["name"],
                "os": "iOS " + device.get("osVersionNumber", "?"), "state": connection["tunnelState"],
            })
    except (OSError, ValueError, KeyError, TypeError, AttributeError) as error:
        raise BuildError(f"invalid devicectl device list: {error}") from error
    return result


def devices(*, platform: str = "all") -> list[dict]:
    result = []
    if platform in ("all", "sim"):
        result.extend(_simulators())
    if platform in ("all", "device"):
        result.extend(_phones())
    for item in result:
        print("{platform:6} {udid}  {name} ({os}, {state})".format(**item))
    if not result:
        print("No matching iOS devices found.")
    return result


def _select(*, platform: str, device: str | None, booted: bool = False) -> str:
    if device is not None and not device.strip():
        raise BuildError("--device requires a nonempty name or UDID", exit_code=2)
    simulator = platform == "sim"
    selector = device or os.environ.get("SIMULATOR_UDID" if simulator else "DEVICE_UDID")
    choices = _simulators() if simulator else _phones()
    if selector:
        choices = [item for item in choices if selector in (item["udid"], item["name"])]
    elif simulator:
        choices = [item for item in choices if item["state"] == "Booted"] or choices
    if len(choices) != 1:
        reason = "multiple matching devices" if choices else "no matching device"
        raise BuildError(
            f"{reason} for {selector or platform!r}. Select a UDID with --device "
            f"(see: python3 build.py devices {platform})", exit_code=2,
        )
    if booted and choices[0]["state"] != "Booted":
        raise BuildError("logs sim requires a booted simulator. Start it with 'run sim' first", exit_code=2)
    return choices[0]["udid"]


def _bundle_id(app: Path, *, macos: bool = False) -> str:
    path = app / "Contents/Info.plist" if macos else app / "Info.plist"
    try:
        with path.open("rb") as file:
            identifier = plistlib.load(file)["CFBundleIdentifier"]
    except (OSError, ValueError, KeyError, TypeError, plistlib.InvalidFileException, ExpatError) as error:
        raise BuildError(f"could not identify {app}: {error}") from error
    if identifier != "io.proxycat.Pcat" and not (macos and identifier == "io.proxycat.Pcat.Preview"):
        raise BuildError(f"unexpected ProxyCat app identifier: {identifier}")
    return identifier


def run_ios(
    *, platform: str, device: str | None = None, configuration: str | None = None,
    derived_data: Path | None = None, team: str | None = None,
) -> Path:
    simulator = platform == "sim"
    if not simulator and not (team or os.environ.get("XCODE_DEVELOPMENT_TEAM")):
        raise BuildError("run device requires --team or XCODE_DEVELOPMENT_TEAM", exit_code=2)
    udid = _select(platform=platform, device=device)
    destination = "iOS Simulator" if simulator else "iOS"
    configuration = configuration or os.environ.get("CONFIGURATION") or DEFAULT_CONFIGURATION
    derived_data = derived_data or BUILD_DIR / f"run-{platform}"
    xcode.build_ios(
        simulator=simulator, scheme=DEFAULT_SCHEME, configuration=configuration, team=team,
        destination=f"platform={destination},id={udid}", derived_data=derived_data,
    )
    sdk = "iphonesimulator" if simulator else "iphoneos"
    app = derived_data / "Build/Products" / f"{configuration}-{sdk}" / "ProxyCat.app"
    identifier = _bundle_id(app)
    if simulator:
        run(["xcrun", "simctl", "bootstatus", udid, "-b"])
        run(["xcrun", "simctl", "install", udid, app])
        run(["xcrun", "simctl", "launch", "--terminate-running-process", udid, identifier])
    else:
        run(["xcrun", "devicectl", "device", "install", "app", "--device", udid, app])
        run(["xcrun", "devicectl", "device", "process", "launch",
             "--device", udid, "--terminate-existing", identifier])
    print(f"==> Launched {app} on {udid}")
    return app


def run_macos(
    *, app: Path | None = None, install: bool = False, configuration: str | None = None,
    team: str | None = None, adhoc: bool = False, derived_data: Path | None = None,
) -> Path | None:
    if app is None:
        return workflows.build_macos(
            configuration=configuration, team=team, adhoc=adhoc, unsigned=False,
            derived_data=derived_data, install=install, launch=True,
        )
    if configuration or team or adhoc or derived_data:
        raise BuildError("--app cannot be combined with macOS build options", exit_code=2)
    if app.suffix != ".app":
        raise BuildError("--app requires a macOS .app bundle", exit_code=2)
    _bundle_id(app, macos=True)
    if install:
        app = xcode.install_macos_app(app)
    xcode.open_macos_app(app)
    return app


def logs(
    *, platform: str, target: str = "all", device: str | None = None,
    last: str | None = None, follow: bool = False,
) -> list[str] | None:
    if platform == "macos" and device:
        raise BuildError("--device does not apply to macOS", exit_code=2)
    if platform == "device" and follow:
        raise BuildError("device logs require a time range. Use --last 5m", exit_code=2)
    if follow and (display.get().json or display.get().quiet):
        raise BuildError("--follow requires live output. Use --last with --json or --quiet", exit_code=2)
    if last is not None and not re.fullmatch(r"[1-9][0-9]*[smhd]?", last):
        raise BuildError("--last requires a positive duration such as 30s, 5m or 1h", exit_code=2)
    processes = _PROCESSES.values() if target == "all" else [_PROCESSES[target]]
    predicate = " OR ".join(f'process == "{name}"' for name in processes)
    filters = ["--style", "compact", "--predicate", predicate]
    command = ["/usr/bin/log"]
    if platform == "sim":
        udid = _select(platform=platform, device=device, booted=True)
        command = ["xcrun", "simctl", "spawn", udid, "log"]
    if follow:
        run([*command, "stream", "--level", "debug", *filters])
        return None
    show = [*command, "show", "--info", "--debug", *filters]
    last = last or "5m"
    if platform == "device":
        udid = _select(platform=platform, device=device)
        with tempfile.TemporaryDirectory() as folder:
            archive = Path(folder) / "ProxyCat.logarchive"
            run(["/usr/bin/log", "collect", "--device-udid", udid, "--last", last,
                 "--predicate", predicate, "--output", archive])
            result = run([*show, "--archive", archive], capture=True)
    else:
        result = run([*show, "--last", last], capture=True)
    print(result.stdout, end="")
    return result.stdout.splitlines()


def screenshots(
    *, device: str | None = None, only: list[str] | None = None,
    derived_data: Path | None = None, output: Path | None = None,
) -> dict:
    udid = _select(platform="sim", device=device)
    output = output or BUILD_DIR / "screenshots"
    try:
        output.mkdir(parents=True, exist_ok=True)
        folder = Path(tempfile.mkdtemp(prefix="run-", dir=output))
    except OSError as error:
        raise BuildError(f"cannot create screenshot directory: {error}") from error
    bundle = folder / "Tests.xcresult"
    images = folder / "attachments"
    print(f"==> Screenshot results: {folder}")
    xcode.test(
        simulator=True, ui=True, only=only or list(_SCREENSHOT_TESTS),
        destination=f"platform=iOS Simulator,id={udid}", derived_data=derived_data,
        result_bundle=bundle,
    )
    run(["xcrun", "xcresulttool", "export", "attachments", "--path", bundle, "--output-path", images])
    files = sorted(
        path for path in images.glob("*")
        if path.is_file() and path.suffix.lower() in (".png", ".jpg", ".jpeg", ".heic")
    )
    if not files:
        raise BuildError(f"no screenshots in {bundle}. Select tests that keep image attachments")
    if not only and len(files) < len(_SCREENSHOT_TESTS):
        raise BuildError(f"incomplete default screenshot set in {bundle}: {len(files)} image(s)")
    for path in files:
        print(f"==> {path}")
    return {"result_bundle": str(bundle), "images": [str(path) for path in files]}


def _path(value: str) -> Path:
    return Path(value).expanduser().absolute()


def register(add, commands) -> None:
    group = commands(add("run", "Build and launch ProxyCat"), "platform")
    sim = group("sim", "Build, install and launch on an iOS Simulator", run_ios, platform="sim")
    device = group("device", "Build, install and launch on a paired iOS device", run_ios, platform="device")
    mac = group("macos", "Build and open ProxyCat or use an existing app", run_macos)
    for platform in (sim, device, mac):
        platform.add_argument("-c", "--configuration", choices=("Debug", "Release"))
    device.add_argument("--team", help="Apple team ID (default: $XCODE_DEVELOPMENT_TEAM)")
    signing = mac.add_mutually_exclusive_group()
    signing.add_argument("--team", help="Apple team ID for VPN-enabled signing")
    signing.add_argument("--adhoc", action="store_true", help="build the isolated preview")
    mac.add_argument("--app", type=_path, help="open an existing ProxyCat.app without building")
    mac.add_argument("--install", action="store_true", help="install in /Applications before opening")
    listing = add("devices", "List iOS simulators and paired devices", devices)
    listing.add_argument("platform", nargs="?", choices=("all", "sim", "device"), default="all")
    log = add("logs", "Read unified logs for ProxyCat and its tunnel extension", logs)
    log.add_argument("platform", nargs="?", choices=("sim", "device", "macos"), default="macos")
    log.add_argument("--target", choices=("all", *_PROCESSES), default="all")
    mode = log.add_mutually_exclusive_group()
    mode.add_argument("--last", help="time range, e.g. 30s or 1h (default: 5m)")
    mode.add_argument("--follow", action="store_true", help="stream live logs on macOS or a booted simulator")
    shots = add("screenshots", "Run iOS UI tests and export their screenshot attachments", screenshots)
    shots.add_argument("--only", action="append", metavar="SUITE[/TEST]",
                       help="repeat to select tests (default: node options and MITM settings)")
    shots.add_argument("--output", type=_path, help="parent of a new run directory (default: build/screenshots)")
    for parser in (sim, device, mac, shots):
        parser.add_argument("--derived-data", type=_path, help="Xcode DerivedData directory")
    for parser in (sim, device, log, shots):
        parser.add_argument("--device", help="iOS device name or UDID (default: $SIMULATOR_UDID or $DEVICE_UDID)")
