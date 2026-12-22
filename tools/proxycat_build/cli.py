"""Command-line interface for the ProxyCat build tools."""

from __future__ import annotations

import argparse
import sys
from collections.abc import Callable
from contextlib import redirect_stderr, redirect_stdout
from io import StringIO
from pathlib import Path

from . import (
    __version__,
    asc,
    assets,
    clean,
    development,
    distribution,
    doctor,
    mihomo,
    project,
    quality,
    release,
    signing,
    testflight,
    workflows,
    xcode,
)
from .app_icon import OUT as ICON_OUTPUT
from .app_icon import write as write_app_icon
from .output import Display, execute, publish

_EXAMPLES = """\
Quick start
  python3 build.py setup --assets
  python3 build.py build sim
  python3 build.py build device --team ABCDE12345
  python3 build.py build macos --adhoc --run
  python3 build.py ci
  python3 build.py testflight upload ios --dry-run
  python3 build.py asc status --json

Run 'python3 build.py COMMAND --help' for options. See docs/build.md for the full guide.
"""

# Translate only the command prefix. Values, refs and arguments after -- are opaque.
_LEGACY = {
    "all": ("setup",),
    "all-obf": ("setup",),
    "libmihomo": ("core", "build"),
    "libmihomo-obf": ("core", "build"),
    "mihomo-init": ("core", "init"),
    "mihomo-upgrade": ("core", "update"),
    "mihomo-checkout": ("core", "checkout"),
    "sim": ("build", "sim"),
    "macos": ("build", "macos"),
    "geo-assets": ("assets", "fetch", "geo"),
    "ui-assets": ("assets", "fetch", "ui"),
    "clean-assets": ("assets", "clean"),
    "app-icon": ("assets", "icon"),
}


_GLOBAL = ("--dry-run", "--json", "--verbose", "--quiet")


def _common(parser: argparse.ArgumentParser) -> None:
    group = parser.add_argument_group("Output")
    group.add_argument("--dry-run", action="store_true", default=argparse.SUPPRESS,
                       help="preview steps without running commands or contacting services")
    group.add_argument("--json", action="store_true", default=argparse.SUPPRESS,
                       help="write a single JSON response")
    group.add_argument("--verbose", action="store_true", default=argparse.SUPPRESS,
                       help="include command details")
    group.add_argument("--quiet", action="store_true", default=argparse.SUPPRESS,
                       help="suppress normal progress output")


class _BuildParser(argparse.ArgumentParser):
    """Argparse uses this type for every nested parser, including optional subcommands."""

    def __init__(self, **kwargs):
        super().__init__(**kwargs)
        _common(self)
        self.set_defaults(_route=self.prog.removeprefix("build.py "), _summary=self.description)


def _parse_args(parser: argparse.ArgumentParser, argv: list[str]) -> argparse.Namespace:
    # Extract output flags before legacy-prefix translation. Everything after --
    # belongs to XcodeGen or to a positional argument, even a literal --dry-run.
    end = argv.index("--") if "--" in argv else len(argv)
    prefix = [arg for arg in argv[:end] if arg in _GLOBAL]
    argv = [arg for arg in argv[:end] if arg not in _GLOBAL] + argv[end:]
    if not argv:
        return parser.parse_args(prefix)
    name, *rest = argv
    if name in _LEGACY:
        argv = [*_LEGACY[name], *rest]
    elif name == "assets" and (not rest or rest[0] in assets.KINDS):
        argv = ["assets", "fetch", *rest]
    elif name == "build" and (
        not rest or (rest[0].startswith("-") and rest[0] not in ("-h", "--help"))
    ):
        argv = ["build", "device", *rest]
    args = parser.parse_args(prefix + argv)
    if name in ("all-obf", "libmihomo-obf"):
        args.obfuscate = True
    return args


def _commands(
    parent: argparse.ArgumentParser, metavar: str | None = None
) -> Callable[..., argparse.ArgumentParser]:
    group = parent.add_subparsers(
        title="Commands", metavar=metavar or "command", required=metavar is not None,
        dest="command" if metavar is None else argparse.SUPPRESS,
    )

    def add(
        name: str, summary: str, handler: Callable[..., object] | None = None,
        **defaults: object,
    ) -> argparse.ArgumentParser:
        parser = group.add_parser(name, help=summary, description=summary, allow_abbrev=False)
        if handler is not None:
            parser.set_defaults(handler=handler, **defaults)
        return parser

    return add


def _core_options(parser: argparse.ArgumentParser) -> None:
    parser.add_argument(
        "--target", default="all", choices=tuple(mihomo.BUILD_TARGETS),
        type=lambda value: "macos" if value == "mac" else value,
        help="XCFramework slices to produce (default: all)",
    )
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--obfuscate", action="store_true", help="build through garble")
    group.add_argument(
        "--no-obfuscate", dest="obfuscate", action="store_false", help="force a plain build"
    )
    parser.set_defaults(obfuscate=None)
    parser.add_argument("--garble-flags", help='extra flags, e.g. --garble-flags="-literals -tiny"')
    parser.add_argument("--gomobile", help="executable path (default: $GOMOBILE or gomobile)")


def _core_commands(parser: argparse.ArgumentParser) -> None:
    add = _commands(parser, "action")
    add("init", "Initialize the mihomo submodule", mihomo.initialize)
    add("tools", "Install gomobile and gobind at the pinned Go module version", mihomo.install_tools)
    _core_options(add("build", "Build Libmihomo.xcframework", mihomo.build))
    add("update", "Check out origin/Meta and rebuild all slices", mihomo.upgrade)
    checkout = add("checkout", "Check out a mihomo revision and rebuild all slices", mihomo.checkout)
    checkout.add_argument("ref", help="tag, commit or branch in the mihomo submodule")


def _absolute_path(value: str) -> Path:
    return Path(value).expanduser().absolute()


def _derived_data(parser: argparse.ArgumentParser) -> None:
    parser.add_argument("--derived-data", type=_absolute_path, help="Xcode DerivedData directory")


def _build_commands(parser: argparse.ArgumentParser) -> None:
    add = _commands(parser, "platform")
    sim = add("sim", "Build for the iOS Simulator without signing", xcode.build_ios, simulator=True)
    device = add("device", "Build for a signed iOS device", xcode.build_ios, simulator=False)
    mac = add("macos", "Build the native macOS app and tunnel", workflows.build_macos)
    for platform in (sim, device, mac):
        platform.add_argument("-c", "--configuration", help="Xcode configuration (default: Debug)")
        _derived_data(platform)
    for ios in (sim, device):
        ios.add_argument("--scheme", help="Xcode scheme (default: Pcat)")
        ios.add_argument("--destination", help="xcodebuild destination")
    device.add_argument("--team", help="Apple team ID (default: $XCODE_DEVELOPMENT_TEAM)")
    signing = mac.add_mutually_exclusive_group()
    signing.add_argument("--team", help="Apple team ID for VPN-enabled signing")
    signing.add_argument("--adhoc", action="store_true", help="build an isolated UI preview")
    signing.add_argument("--unsigned", action="store_true", help="compile only, without signing (CI)")
    mac.add_argument("--install", action="store_true", help="install Release in /Applications")
    mac.add_argument("--run", dest="launch", action="store_true", help="open the app")


def _test_commands(parser: argparse.ArgumentParser) -> None:
    add = _commands(parser, "suite")
    add("python", "Run the build tool tests", workflows.test_python)
    add("go", "Run the libmihomo Go tests", workflows.test_go)
    sim = add("sim", "Run tests on an iOS Simulator", xcode.test, simulator=True)
    mac = add("macos", "Run tests on this Mac", xcode.test, simulator=False)
    sim.add_argument("--destination", help="override $SIMULATOR_UDID or $SIM_DESTINATION")
    for platform in (sim, mac):
        platform.add_argument("--ui", action="store_true", help="run PcatUITests instead of Library")
        platform.add_argument(
            "--only", action="append", metavar="SUITE[/TEST]",
            help="restrict the selected target to a suite or test (repeatable)",
        )
        _derived_data(platform)
        platform.add_argument("--result-bundle", type=_absolute_path, help="output .xcresult path")
    snapshots = add("snapshots", "Compare iOS snapshots in all languages", workflows.test_snapshots)
    snapshots.add_argument(
        "--device", help="simulator name or UDID (default: $SIMULATOR_UDID or iPhone 17 Pro)"
    )
    _derived_data(snapshots)


def _asset_commands(parser: argparse.ArgumentParser) -> None:
    add = _commands(parser, "action")
    fetch = add("fetch", "Download bundled assets", assets.fetch)
    remove = add("clean", "Clear downloaded assets and keep placeholders", assets.clean)
    for action in (fetch, remove):
        action.add_argument("kind", nargs="?", choices=assets.KINDS, default="all")
    icon = add("icon", "Export a standalone app icon PNG (requires Pillow)", write_app_icon)
    icon.add_argument(
        "--output", type=Path, default=ICON_OUTPUT, help="default: build/AppIcon-1024.png"
    )


def _generate_project(*, xcodegen_args: list[str], team: str | None) -> None:
    if xcodegen_args[:1] == ["--"]:
        xcodegen_args = xcodegen_args[1:]
    project.generate(*xcodegen_args, team=team)


def _parser() -> argparse.ArgumentParser:
    parser = _BuildParser(
        prog="build.py", description="Build ProxyCat for iOS and macOS.",
        epilog=_EXAMPLES, formatter_class=argparse.RawDescriptionHelpFormatter,
        allow_abbrev=False,
    )
    parser.add_argument("--version", action="version", version=f"%(prog)s {__version__}")
    add = _commands(parser)
    setup = add("setup", "Initialize mihomo, build the core and recreate the project", workflows.setup)
    _core_options(setup)
    setup.add_argument(
        "--assets", dest="fetch_assets", action="store_true", help="also fetch geo and UI assets"
    )
    setup.add_argument("--team", help="Apple team ID (default: $XCODE_DEVELOPMENT_TEAM)")
    _build_commands(add("build", "Build the app for sim, device or macOS"))
    _core_commands(add("core", "Manage mihomo and build the XCFramework"))
    generate = add("project", "Generate ProxyCat.xcodeproj with XcodeGen", _generate_project)
    generate.add_argument("--team", help="Apple team ID (default: $XCODE_DEVELOPMENT_TEAM)")
    generate.add_argument(
        "xcodegen_args", nargs=argparse.REMAINDER, help="forward arguments after --"
    )
    _asset_commands(add("assets", "Fetch or clear assets and export the app icon"))
    development.register(add, _commands)
    _test_commands(add("test", "Run Python, Go, Library or UI tests"))
    quality.register(add, _commands)
    signing.register(add, _commands)
    distribution.register(add, _commands)
    asc.register(add, _commands)
    testflight.register(add, _commands)
    release.register(add, _commands)
    remove = add("clean", "Remove generated build products", clean.clean)
    remove.add_argument("target", choices=clean.TARGETS, nargs="?", default="all")
    remove.add_argument("--go-cache", action="store_true", help="also clear the shared Go cache")
    add("doctor", "Check the toolchain, submodule and generated files", doctor.doctor)
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = _parser()
    argv = sys.argv[1:] if argv is None else argv
    flags = argv[:argv.index("--")] if "--" in argv else argv
    if "--json" in flags:
        messages = StringIO()
        try:
            with redirect_stdout(messages), redirect_stderr(messages):
                args = _parse_args(parser, argv)
        except SystemExit as exit_status:
            code = int(exit_status.code or 0)
            return publish("", Display(json=True, dry_run="--dry-run" in flags), code,
                           error=messages.getvalue().strip() if code else None,
                           result=None if code else messages.getvalue())
    else:
        args = _parse_args(parser, argv)
    options = vars(args)
    mode = Display(**{key: options.pop(key, False) for key in ("json", "dry_run", "verbose", "quiet")})
    if options.pop("command") is None:
        if mode.json:
            return publish("", mode, 0, parser.format_help())
        parser.print_help()
        return 0
    command = options.pop("_route")
    if mode.verbose and mode.quiet:
        return publish(command, mode, 2, error="--quiet and --verbose are mutually exclusive")
    return execute(command, options.pop("_summary"), options.pop("handler"), options, mode)
