"""Per-invocation output policy and preview plans. Planning never calls a handler."""

from __future__ import annotations

import io
import json
import sys
from contextlib import ExitStack, redirect_stderr, redirect_stdout
from contextvars import ContextVar
from dataclasses import dataclass

from .config import BuildError


@dataclass(frozen=True)
class Display:
    json: bool = False
    quiet: bool = False
    verbose: bool = False
    dry_run: bool = False


_DEFAULT = Display()
display = ContextVar("build_display", default=_DEFAULT)


_STATIC_STEPS: dict[str, list[str]] = {
    "asc submit": ["Resolve the exact processed build and App Store version",
                   "Check for unrelated review items", "Select manual release and associate the build",
                   "Submit this version for review"],
    "asc release": ["Check for PENDING_DEVELOPER_RELEASE", "Request publication of this approved version"],
    "release prepare": ["Validate version and release notes",
                        "Update VERSION and archive the unreleased changelog",
                        "Regenerate the Xcode project"],
    "release package": ["Verify MeowCore device and macOS slices and bundled assets",
                        "Archive an unsigned iOS device app and verify the IPA and extensions",
                        "Build the isolated macOS preview without VPN and verify the DMG",
                        "Save both packages locally without publishing"],
    "release github": ["Verify the release tag and select release files",
                       "Create the GitHub release and attach files"],
}


def _steps(command: str, args: dict, summary: str) -> list[str]:
    """Describe side effects even on a machine without a toolchain or credentials."""
    if command in _STATIC_STEPS:
        return list(_STATIC_STEPS[command])
    platform = args.get("platform") or command.split()[-1]
    if command in ("setup", "core tools", "core build"):
        from .meow import BUILD_TARGETS, SLICES, triples

        target = args["target"]
        if command == "core tools":
            return ["rustup target add " + " ".join(triples(target))]
        steps = ["Initialize and verify the meow-rs gitlink" if command == "setup" else "Verify the meow-rs gitlink"]
        if args.get("fetch_assets"):
            steps.append("Fetch geo and UI assets")
        for name in BUILD_TARGETS[target]:
            spec = SLICES[name]
            deployment = "=".join(spec.deployment)
            for triple in spec.architectures.values():
                steps.append(f"{deployment} cargo build --locked --release --target {triple} --lib (libmeow)")
            if len(spec.architectures) > 1:
                steps.append(f"lipo -create {' '.join(spec.architectures)} for {name}")
        steps.extend(["xcodebuild -create-xcframework with libmeowcore.a and libmeow/include",
                      "Verify architectures, deployment targets, headers and symbols before replacing MeowCore.xcframework"])
        if command == "setup":
            steps.append("Recreate ProxyCat.xcodeproj, preserving user settings")
        return steps
    if command == "clean":
        targets = {"core": "MeowCore.xcframework", "project": "ProxyCat.xcodeproj", "build": "build/"}
        selected = args["target"]
        steps = [f"Remove {path}" for name, path in targets.items() if selected in ("all", name)]
        if args["rust_cache"]:
            steps.append("Remove libmeow/target/")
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
    if command in ("archive ios", "archive macos", "archive all"):
        return ["Verify MeowCore slices or build missing release inputs", summary]
    if command.startswith(("asc upload", "testflight upload", "asc validate")):
        return [
            *(["Read archive metadata"] if args.get("archive") else
              ["Verify MeowCore slices or build missing release inputs", f"Archive ProxyCat for {platform}"]),
            "Verify bundle ID, platform, version and build number",
            *(["Check App Store Connect for a duplicate build"] if "upload" in command else []),
            "Run Xcode validation" if "validate" in command else "Upload the archive to App Store Connect",
        ]
    if command in ("ci", "release check"):
        steps = ["Check Git, VERSION and CHANGELOG.md"]
        if command == "release check":
            steps.append("Check the pinned submodule, identities and provisioning profiles")
        if args.get("lint"):
            steps.append("Run source linters")
        if not args.get("skip_tests"):
            steps.append(f"Run Rust, Python and {args.get('swift', 'macos')} Library tests")
        return steps
    if command == "format" and args.get("check"):
        return ["Check formatting without editing source files"]
    if command == "testflight notes" and args.get("preview"):
        return ["Render TestFlight notes locally without contacting Apple"]
    return [summary]


def _encode(value):
    return list(value) if isinstance(value, (set, tuple)) else str(value)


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
    else:
        if mode.quiet and code and logs.strip():
            print(logs.rstrip("\n"), file=sys.stderr)
        if error:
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
