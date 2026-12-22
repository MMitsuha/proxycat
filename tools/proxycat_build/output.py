"""Per-invocation output policy and preview plans. Planning never calls a handler."""

from __future__ import annotations

import io
import json
import sys
from contextlib import ExitStack, redirect_stderr, redirect_stdout
from contextvars import ContextVar
from dataclasses import dataclass
from pathlib import Path

from .config import BuildError


@dataclass(frozen=True)
class Display:
    json: bool = False
    quiet: bool = False
    verbose: bool = False
    dry_run: bool = False


_DEFAULT = Display()
display = ContextVar("build_display", default=_DEFAULT)


def _steps(command: str, args: dict, summary: str) -> list[str]:
    """Describe side effects even on a machine without a toolchain or credentials."""
    platform = args.get("platform") or command.split()[-1]
    if command == "setup":
        return [
            "Initialize the mihomo submodule",
            *(["Fetch geo and UI assets"] if args.get("fetch_assets") else []),
            f"Build {args['target']} XCFramework slices",
            "Recreate ProxyCat.xcodeproj, preserving user settings",
        ]
    if command == "clean":
        targets = {"core": "Libmihomo.xcframework", "project": "ProxyCat.xcodeproj", "build": "build/"}
        selected = args["target"]
        steps = [f"Remove {path}" for name, path in targets.items() if selected in ("all", name)]
        if args["go_cache"]:
            steps.append("Clear the shared Go build cache")
        return steps
    if command.startswith(("build ", "run ")):
        if args.get("app"):
            return ["Verify the existing app bundle",
                    *(["Install app"] if args.get("install") else []), "Launch app"]
        return [
            "Generate ProxyCat.xcodeproj", f"Compile for {platform}",
            *(["Install app"] if args.get("install") or command in ("run sim", "run device") else []),
            *(["Launch app"] if command.startswith("run ") or args.get("launch") else []),
        ]
    if command.startswith(("asc upload", "testflight upload", "asc validate")):
        return [
            "Read archive metadata" if args.get("archive") else f"Archive ProxyCat for {platform}",
            "Verify bundle ID, platform, version and build number",
            *(["Check App Store Connect for a duplicate build"] if "upload" in command else []),
            "Run Xcode validation" if "validate" in command else "Upload the archive to App Store Connect",
        ]
    if command.startswith("asc submit"):
        return ["Resolve the exact processed build and App Store version",
                "Check for unrelated review items", "Select manual release and associate the build",
                "Submit this version for review"]
    if command.startswith("asc release"):
        return ["Check for PENDING_DEVELOPER_RELEASE", "Request publication of this approved version"]
    if command == "release prepare":
        return ["Validate version and release notes", "Update VERSION and archive the unreleased changelog",
                "Regenerate the Xcode project"]
    if command == "release package":
        return ["Archive an unsigned iOS device app and verify the IPA and extensions",
                "Build the isolated macOS preview without VPN and verify the DMG",
                "Save both packages locally without publishing"]
    if command == "release github":
        return ["Verify the release tag and select release files", "Create the GitHub release and attach files"]
    if command in ("ci", "release check"):
        steps = ["Check Git, VERSION and CHANGELOG.md"]
        if command == "release check":
            steps.append("Check the pinned submodule, identities and provisioning profiles")
        if args.get("lint"):
            steps.append("Run source linters")
        if not args.get("skip_tests"):
            steps.append(f"Run Go, Python and {args.get('swift', 'macos')} Library tests")
        return steps
    if command == "format" and args.get("check"):
        return ["Check formatting without editing source files"]
    if command == "testflight notes" and args.get("preview"):
        return ["Render TestFlight notes locally without contacting Apple"]
    return [summary]


def _encode(value):
    if isinstance(value, Path):
        return str(value)
    if isinstance(value, (set, tuple)):
        return list(value)
    return str(value)


def publish(command: str, mode: Display, code: int, result=None, error=None, logs="") -> int:
    if mode.json:
        data = {"command": command, "ok": code == 0, "exit_code": code, "dry_run": mode.dry_run}
        if error:
            data["error"] = error
        if result is not None:
            data["result"] = result
        if logs and (mode.verbose or result is None or code):
            data["messages"] = logs.strip().splitlines()
        print(json.dumps(data, ensure_ascii=False, default=_encode))
    elif error:
        print(f"error: {error}", file=sys.stderr)
    return code


def execute(command: str, summary: str, handler, options: dict, mode: Display) -> int:
    if mode.dry_run:
        # Explicit options only. Never read credentials or interpolate secret environment values.
        settings = {k: v for k, v in options.items() if v is not None}
        steps = _steps(command, settings, summary)
        if not mode.json and not mode.quiet:
            print(f"[dry-run] {command}")
            for step in steps:
                print(f"  - {step}")
            for name, value in settings.items():
                print(f"    {name} = {value}")
        return publish(command, mode, 0, {"options": settings, "steps": steps})

    stream = io.StringIO()
    result = error = None
    code = 0
    token = display.set(mode)
    try:
        with ExitStack() as stack:
            if mode.json or mode.quiet:
                stack.enter_context(redirect_stdout(stream))
                stack.enter_context(redirect_stderr(stream))
            if mode.verbose:
                print(f"==> build.py {command}")
            result = handler(**options)
            if isinstance(result, int):
                code, result = result, None
    except BuildError as failure:
        code, error = failure.exit_code, str(failure)
    except (OSError, ValueError) as failure:
        code, error = 1, str(failure)
    except KeyboardInterrupt:
        code, error = 130, "interrupted"
    finally:
        display.reset(token)
    if code and not error:
        error = f"{command} failed"
    return publish(command, mode, code, result, error, stream.getvalue())
