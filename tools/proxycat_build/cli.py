"""Command-line interface for ``build.py``."""

from __future__ import annotations

import argparse
import os
import sys
from collections.abc import Callable
from pathlib import Path

from . import __version__
from . import assets, clean, doctor, mihomo, project, xcode
from .app_icon import OUT as ICON_OUTPUT, write as write_app_icon
from .config import ROOT, BuildError
from .process import capture
from .versions import build_number, marketing_version

_EPILOG = """\
Examples:
  python3 build.py mihomo-init
  python3 build.py assets
  python3 build.py all
  python3 build.py libmihomo --target sim
  python3 build.py libmihomo-obf --garble-flags="-literals -tiny"
  python3 build.py project --team ABCDE12345
  python3 build.py sim
  python3 build.py build --team ABCDE12345
  python3 build.py macos --install
  python3 build.py macos --team ABCDE12345
  python3 build.py doctor
"""


def _add_mihomo_build_options(parser: argparse.ArgumentParser, *, target: bool) -> None:
    if target:
        parser.add_argument(
            "--target",
            choices=tuple(mihomo.BUILD_TARGETS),
            help="slice set to build (default: all)",
        )
    group = parser.add_mutually_exclusive_group()
    group.add_argument(
        "--obfuscate",
        dest="obfuscate",
        action="store_true",
        help="build through garble",
    )
    group.add_argument(
        "--no-obfuscate",
        dest="obfuscate",
        action="store_false",
        help="force a plain build",
    )
    parser.set_defaults(obfuscate=None, target="all")
    parser.add_argument(
        "--garble-flags",
        default=None,
        help='extra garble flags, e.g. "-literals -tiny"',
    )
    parser.add_argument(
        "--gomobile",
        default=None,
        help="gomobile executable (default: $GOMOBILE or gomobile)",
    )


def _add_ios_build_options(parser: argparse.ArgumentParser) -> None:
    parser.add_argument("--configuration", help="xcodebuild configuration")
    parser.add_argument("--scheme", help="xcodebuild scheme")
    parser.add_argument("--destination", help="xcodebuild destination")


def _parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="build.py",
        description="ProxyCat build tool (replaces the former Makefile + shell scripts).",
        epilog=_EPILOG,
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    parser.add_argument("--version", action="version", version=f"%(prog)s {__version__}")
    sub = parser.add_subparsers(dest="command", metavar="command")

    def command(
        name: str, help_text: str, handler: Callable[[argparse.Namespace], int | None]
    ) -> argparse.ArgumentParser:
        subparser = sub.add_parser(name, help=help_text)
        subparser.set_defaults(handler=handler)
        return subparser

    command("version", "print marketing version, build number, git describe", lambda _: _print_version())
    command("doctor", "check build prerequisites and generated artifacts", lambda _: doctor.doctor())

    p = command("project", "generate ProxyCat.xcodeproj with xcodegen", _generate_project)
    p.add_argument("--team", help="Apple development team ID")
    p.add_argument(
        "xcodegen_args",
        nargs=argparse.REMAINDER,
        help="extra arguments forwarded to `xcodegen generate` (use after --)",
    )

    p = command("libmihomo", "build Frameworks/Libmihomo.xcframework", _build_libmihomo)
    _add_mihomo_build_options(p, target=True)

    p = command(
        "libmihomo-obf",
        "obfuscated libmihomo build",
        lambda args: _build_libmihomo(args, force_obfuscate=True),
    )
    _add_mihomo_build_options(p, target=False)

    p = command("all", "initialize mihomo, build libmihomo, and recreate the Xcode project", _all)
    _add_mihomo_build_options(p, target=False)

    p = command(
        "all-obf",
        "initialize mihomo, build obfuscated libmihomo, and recreate the Xcode project",
        lambda args: _all(args, force_obfuscate=True),
    )
    _add_mihomo_build_options(p, target=False)

    command("mihomo-init", "initialize the mihomo submodule", lambda _: mihomo.initialize())
    command("mihomo-upgrade", "checkout origin/Meta and rebuild", lambda _: mihomo.upgrade())
    p = command(
        "mihomo-checkout", "pin mihomo to a ref and rebuild", lambda args: mihomo.checkout(args.ref)
    )
    p.add_argument("ref", help="tag, commit or branch in the mihomo submodule")

    p = command("assets", "download geo databases and/or external UI", lambda args: assets.fetch(args.kind))
    p.add_argument(
        "kind",
        nargs="?",
        choices=("all", "geo", "ui"),
        default="all",
        help="asset subset (default: all)",
    )
    command("geo-assets", "alias for `assets geo`", lambda _: assets.fetch("geo"))
    command("ui-assets", "alias for `assets ui`", lambda _: assets.fetch("ui"))
    command("clean-assets", "empty BundledAssets/{geo,ui}", lambda _: assets.clean())

    p = command("build", "signed device build", _build_device)
    p.add_argument("--team", help="Apple development team ID")
    _add_ios_build_options(p)

    p = command("sim", "unsigned iOS Simulator build", _build_simulator)
    _add_ios_build_options(p)

    p = command("macos", "build the native macOS app and Packet Tunnel extension", _build_macos)
    signing = p.add_mutually_exclusive_group()
    signing.add_argument("--team", help="Apple development team ID for VPN-enabled signing")
    signing.add_argument(
        "--adhoc", action="store_true", help="build an isolated preview of the desktop UI"
    )
    p.add_argument("--configuration", help="xcodebuild configuration")
    p.add_argument(
        "--install", action="store_true",
        help="install Release in /Applications as ProxyCat.app or ProxyCat Preview.app (ad hoc)",
    )
    p.add_argument("--run", action="store_true", help="open the built app")

    command("clean", "remove generated artifacts", lambda _: clean.clean())
    p = command("app-icon", "export a standalone PNG; does not change AppIcon.icon (requires Pillow)", _render_app_icon)
    p.add_argument("--output", type=Path, default=ICON_OUTPUT, help="PNG path (default: build/AppIcon-1024.png)")

    return parser


def _print_version() -> None:
    try:
        describe = capture(
            ["git", "describe", "--tags", "--always", "--dirty"], cwd=ROOT
        )
    except BuildError:
        describe = None
    team = os.environ.get("XCODE_DEVELOPMENT_TEAM") or "<unset>"
    print(f"MARKETING_VERSION  {marketing_version()}")
    print(f"BUILD_NUMBER       {build_number()}")
    print(f"GIT_DESCRIBE       {describe or 'unknown'}")
    print(f"DEVELOPMENT_TEAM   {team}")


def _generate_project(args: argparse.Namespace) -> None:
    extras = args.xcodegen_args
    if extras[:1] == ["--"]:
        extras = extras[1:]
    project.generate(*extras, team=args.team)


def _build_libmihomo(args: argparse.Namespace, *, force_obfuscate: bool = False) -> None:
    mihomo.build(
        target=args.target,
        obfuscate=True if force_obfuscate else args.obfuscate,
        garble_flags=args.garble_flags,
        gomobile=args.gomobile,
    )


def _all(args: argparse.Namespace, *, force_obfuscate: bool = False) -> None:
    mihomo.initialize()
    _build_libmihomo(args, force_obfuscate=force_obfuscate)
    project.generate(recreate=True)


def _build_device(args: argparse.Namespace) -> None:
    xcode.build_device(
        configuration=args.configuration,
        scheme=args.scheme,
        destination=args.destination,
        team=args.team,
    )


def _build_simulator(args: argparse.Namespace) -> None:
    xcode.build_simulator(
        configuration=args.configuration,
        scheme=args.scheme,
        destination=args.destination,
    )


def _build_macos(args: argparse.Namespace) -> None:
    configuration = args.configuration
    if args.install:
        if configuration and configuration != "Release":
            raise BuildError("macos --install requires the Release configuration", exit_code=2)
        configuration = "Release"
    if not mihomo.has_macos_slice():
        mihomo.initialize()
        mihomo.build()
    app = xcode.build_macos(
        configuration=configuration, team=args.team, adhoc=args.adhoc
    )
    if args.install:
        app = xcode.install_macos_app(app)
    if args.run:
        xcode.open_macos_app(app)


def _render_app_icon(args: argparse.Namespace) -> None:
    write_app_icon(args.output)


def main(argv: list[str] | None = None) -> int:
    parser = _parser()
    args = parser.parse_args(argv)
    if args.command is None:
        parser.print_help()
        return 0

    try:
        return args.handler(args) or 0
    except BuildError as error:
        print(f"error: {error}", file=sys.stderr)
        return error.exit_code
    except KeyboardInterrupt:  # pragma: no cover
        print("\ninterrupted", file=sys.stderr)
        return 130
