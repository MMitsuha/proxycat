"""Pinned meow-rs checkout and Apple static-library XCFramework builds."""

from __future__ import annotations

import os
import plistlib
import re
import shutil
import tempfile
from dataclasses import dataclass
from pathlib import Path

from . import versions
from .config import (
    LIBMEOW_DIR, MEOW_DIR, ROOT, XCFRAMEWORK_PATH,
    BuildError, human_size, nonempty_file, read_plist, replace_bundle, sha256_file,
)
from .process import git_capture, require, run


@dataclass(frozen=True)
class Slice:
    platform: str
    variant: str | None
    mach_platform: int  # LC_BUILD_VERSION, mach-o/loader.h
    architectures: dict[str, str]

    @property
    def deployment(self) -> tuple[str, str]:
        if self.platform == "ios":
            return "IPHONEOS_DEPLOYMENT_TARGET", "17.0"
        return "MACOSX_DEPLOYMENT_TARGET", "14.0"


SLICES = {
    "device": Slice("ios", None, 2, {"arm64": "aarch64-apple-ios"}),
    "sim": Slice("ios", "simulator", 7, {"arm64": "aarch64-apple-ios-sim", "x86_64": "x86_64-apple-ios"}),
    "macos": Slice("macos", None, 1, {"arm64": "aarch64-apple-darwin", "x86_64": "x86_64-apple-darwin"}),
}
BUILD_TARGETS = {"all": tuple(SLICES), **{name: (name,) for name in SLICES}, "release": ("device", "macos")}
_LIBRARY = "libmeowcore.a"
_HEADERS = ("proxycat_core.h", "module.modulemap")
_PROVENANCE = "ProxyCatBuild.plist"


def triples(target: str) -> list[str]:
    if target not in BUILD_TARGETS:
        raise BuildError(f"unknown core target: {target!r}", exit_code=2)
    return [triple for name in BUILD_TARGETS[target] for triple in SLICES[name].architectures.values()]


def verify_pin() -> str:
    if not (MEOW_DIR / ".git").exists() or not (MEOW_DIR / "Cargo.toml").is_file():
        raise BuildError("missing meow-rs submodule. Run: python3 build.py core init")
    entry = git_capture(ROOT, "ls-files", "--stage", "--", "meow-rs") or ""
    pin = re.fullmatch(r"160000 ([0-9a-f]+) 0\tmeow-rs", entry)
    if not pin:
        raise BuildError("missing or conflicted meow-rs gitlink")
    if git_capture(MEOW_DIR, "rev-parse", "HEAD") != pin[1]:
        raise BuildError(
            f"meow-rs does not match gitlink {pin[1]}. "
            "Review changes or run git submodule update --init -- meow-rs"
        )
    status = run(["git", "status", "--porcelain", "--untracked-files=all"], cwd=MEOW_DIR, capture=True, quiet=True)
    if status.stdout.strip():
        raise BuildError("meow-rs has local changes. Save them before using the pinned core")
    return pin[1]


def initialize() -> None:
    if not (MEOW_DIR / ".git").exists():
        run(["git", "submodule", "update", "--init", "--recursive", "--", "meow-rs"], cwd=ROOT)
    print(f"==> meow-rs {verify_pin()}")


def checkout(ref: str) -> None:
    ref = ref.strip()
    if not ref or ref.startswith("-"):
        raise BuildError("expected a meow-rs revision", exit_code=2)
    initialize()
    cargo = require("cargo")
    run(["git", "fetch", "--tags", "origin"], cwd=MEOW_DIR)
    for name in (f"refs/tags/{ref}", f"refs/remotes/origin/{ref}", ref):
        commit = git_capture(MEOW_DIR, "rev-parse", "--verify", "--end-of-options", f"{name}^{{commit}}")
        if commit:
            break
    else:
        raise BuildError(f"unknown meow-rs revision: {ref}")
    run(["git", "checkout", "--detach", commit], cwd=MEOW_DIR)
    # Explicit updates may refresh path dependencies. Normal tests and builds stay locked.
    run([cargo, "metadata", "--format-version", "1"], cwd=LIBMEOW_DIR, capture=True)
    print(f"Review meow-rs {commit} and libmeow/Cargo.lock. Stage both before rebuilding the core.")


def upgrade() -> None:
    checkout("origin/main")


def install_tools(*, target: str = "all") -> None:
    run([require("rustup"), "target", "add", *triples(target)], cwd=LIBMEOW_DIR)


def installed_targets() -> set[str]:
    result = run([require("rustup"), "target", "list", "--installed"], cwd=LIBMEOW_DIR,
                 capture=True, quiet=True)
    return set(result.stdout.split())


def _libraries(bundle: Path) -> dict[str, Path]:
    """Require Xcode's static library layout, including its C module and all expected CPUs."""
    try:
        libraries = read_plist(bundle / "Info.plist").get("AvailableLibraries")
    except BuildError:
        return {}
    if not isinstance(libraries, list):
        return {}
    result = {}
    for entry in libraries:
        if not isinstance(entry, dict):
            continue
        identifier = entry.get("LibraryIdentifier")
        archs = entry.get("SupportedArchitectures")
        if (not isinstance(identifier, str) or not re.fullmatch(r"[a-zA-Z0-9_-]+", identifier)
                or not isinstance(archs, list) or not all(isinstance(arch, str) for arch in archs)
                or entry.get("LibraryPath") != _LIBRARY or entry.get("BinaryPath", _LIBRARY) != _LIBRARY
                or entry.get("HeadersPath") != "Headers"):
            continue
        directory = bundle / identifier
        binary = directory / _LIBRARY
        if not nonempty_file(binary) or not all(nonempty_file(directory / "Headers" / h) for h in _HEADERS):
            continue
        for name, spec in SLICES.items():
            if (entry.get("SupportedPlatform") == spec.platform
                    and entry.get("SupportedPlatformVariant") == spec.variant
                    and sorted(archs) == sorted(spec.architectures)):
                result[name] = binary
    return result


def available_slices() -> set[str]:
    return set(_libraries(XCFRAMEWORK_PATH))


def has_macos_slice() -> bool:
    return "macos" in available_slices()


def _verify_binary(binary: Path, spec: Slice) -> None:
    xcrun = require("xcrun")
    archs = run([xcrun, "lipo", "-archs", binary], capture=True).stdout.split()
    if sorted(archs) != sorted(spec.architectures):
        raise BuildError(f"unexpected architectures in {binary}: {archs}")
    for arch in archs:
        commands = run([xcrun, "otool", "-arch", arch, "-l", binary], capture=True).stdout
        versions = re.findall(r"\bplatform\s+(\d+)\s+minos\s+([\d.]+)", commands)
        if not versions or any(int(platform) != spec.mach_platform for platform, _ in versions):
            raise BuildError(f"wrong Apple SDK in {binary} ({arch})")
        # rust-std also ships objects with older LC_VERSION_MIN_* commands.
        legacy = re.findall(r"cmd LC_VERSION_MIN_(\w+)\s+cmdsize \d+\s+version ([\d.]+)", commands)
        expected = "IPHONEOS" if spec.platform == "ios" else "MACOSX"
        if any(platform != expected for platform, _ in legacy):
            raise BuildError(f"wrong legacy Apple SDK in {binary} ({arch})")
        minimum = max(tuple(map(int, version.split("."))) for _, version in versions + legacy)
        if minimum != tuple(map(int, spec.deployment[1].split("."))):
            raise BuildError(f"unexpected minimum OS in {binary} ({arch}), expected {spec.deployment[1]}")
    # Apple nm's LLVM reader can be older than rustc's. Inspect the Mach-O
    # symbol tables without decoding rust-std's embedded LLVM bitcode.
    symbols = run([xcrun, "nm", "-arch", "all", "-u", "--no-llvm-bc", binary], capture=True).stdout
    if "JSContextGroupSetExecutionTimeLimit" in symbols:
        raise BuildError(f"private JavaScriptCore API in {binary}")


def _build_inputs() -> dict:
    files = [LIBMEOW_DIR / name for name in ("Cargo.toml", "Cargo.lock", "build.rs")]
    files.extend(path for path in (LIBMEOW_DIR / "src").rglob("*") if path.is_file())
    return {
        "gitlink": verify_pin(),
        "wrapper": {str(path.relative_to(LIBMEOW_DIR)): sha256_file(path) for path in files},
    }


def verify_slices(bundle: Path, required: tuple[str, ...]) -> dict[str, bytes]:
    libraries = _libraries(bundle)
    for name in required:
        if name not in libraries:
            raise BuildError(f"missing or incomplete {name} slice in {bundle}")
        binary = libraries[name]
        for file in _HEADERS:
            if (binary.parent / "Headers" / file).read_bytes() != (LIBMEOW_DIR / "include" / file).read_bytes():
                raise BuildError(f"stale {file} in {name} slice")
        _verify_binary(binary, SLICES[name])
    return {name: sha256_file(libraries[name]) for name in required}


def verify_distribution(*required: str) -> None:
    """Only distribute slices produced with the current gitlink and locked wrapper."""
    stale = "stale or unverified MeowCore. Run: python3 build.py core build --target release"
    try:
        recorded = read_plist(XCFRAMEWORK_PATH / _PROVENANCE)
    except BuildError as error:
        raise BuildError(stale) from error
    binaries = recorded.get("libraries")
    if recorded.get("inputs") != _build_inputs() or not isinstance(binaries, dict):
        raise BuildError(stale)
    for name, digest in verify_slices(XCFRAMEWORK_PATH, required).items():
        if binaries.get(name) != digest:
            raise BuildError(stale)


def _build_library(work: Path, name: str, cargo: str) -> Path:
    spec = SLICES[name]
    env = {k: v for k, v in os.environ.items() if not k.endswith("_DEPLOYMENT_TARGET") and k != "SDKROOT"}
    variable, minimum = spec.deployment
    env[variable] = minimum
    env["CARGO_TARGET_DIR"] = str(LIBMEOW_DIR / "target")
    inputs = []
    for triple in spec.architectures.values():
        run([cargo, "build", "--locked", "--release", "--target", triple, "--lib"], cwd=LIBMEOW_DIR, env=env)
        binary = LIBMEOW_DIR / "target" / triple / "release" / _LIBRARY
        if not nonempty_file(binary):
            raise BuildError(f"Cargo did not produce {binary}")
        inputs.append(binary)
    if len(inputs) == 1:
        return inputs[0]
    output = work / name / _LIBRARY
    output.parent.mkdir()
    run([require("xcrun"), "lipo", "-create", *inputs, "-output", output])
    return output


def build(*, target: str = "all") -> Path:
    requested = triples(target)
    inputs = _build_inputs()
    cargo, xcodebuild = require("cargo"), require("xcodebuild")
    require("cmake", hint="install with: brew install cmake")
    missing = set(requested) - installed_targets()
    if missing:
        raise BuildError(
            f"missing Rust targets: {', '.join(sorted(missing))}. "
            f"Run: python3 build.py core tools --target {target}"
        )
    print(f"==> Building meow-rs {versions.meow_version()} ({inputs['gitlink']}) for {target}")
    XCFRAMEWORK_PATH.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=XCFRAMEWORK_PATH.parent, prefix=".meow-") as tmp:
        work = Path(tmp)
        headers = work / "Headers"
        headers.mkdir()
        for file in _HEADERS:
            shutil.copy2(LIBMEOW_DIR / "include" / file, headers / file)
        staged = work / XCFRAMEWORK_PATH.name
        command = [xcodebuild, "-create-xcframework"]
        for name in BUILD_TARGETS[target]:
            binary = _build_library(work, name, cargo)
            command.extend(["-library", binary, "-headers", headers])
        run([*command, "-output", staged], cwd=ROOT)
        binaries = verify_slices(staged, BUILD_TARGETS[target])
        if _build_inputs() != inputs:
            raise BuildError("meow-rs or libmeow changed during the build. Retry the core build")
        (staged / _PROVENANCE).write_bytes(plistlib.dumps({"inputs": inputs, "libraries": binaries}))
        replace_bundle(staged, XCFRAMEWORK_PATH)
    size = sum(file.stat().st_size for file in XCFRAMEWORK_PATH.rglob("*") if file.is_file())
    print(f"==> Built {XCFRAMEWORK_PATH} ({human_size(size)})")
    return XCFRAMEWORK_PATH
