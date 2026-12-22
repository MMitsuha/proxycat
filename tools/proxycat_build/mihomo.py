"""mihomo submodule lifecycle and gomobile/xcframework builds."""

from __future__ import annotations

import os
import plistlib
import shlex
import tempfile
from collections.abc import Iterator, Mapping
from contextlib import contextmanager
from pathlib import Path
from xml.parsers.expat import ExpatError

from .config import (
    DEFAULT_GOGARBLE,
    LIBMIHOMO_DIR,
    MIHOMO_DIR,
    ROOT,
    XCFRAMEWORK_PATH,
    BuildError,
)
from .process import capture, git_succeeds, require, run
from .versions import MihomoBuildInfo, mihomo_build_info

BUILD_TARGETS = {
    "all": "ios,iossimulator,macos",
    "device": "ios",
    "sim": "iossimulator",
    "macos": "macos",
    "release": "ios,macos",
}

_GARBLE_SHIM = """#!/usr/bin/env python3
# Installed by build.py when LIBMIHOMO_OBFUSCATE=1. Only build/install
# are routed through garble; `go env`, `go list`, `go mod`, etc. stay on
# the real toolchain. Garble's own `go` lookups must NOT see this shim,
# so PATH is replaced with LIBMIHOMO_REAL_PATH before exec.
import os
import shlex
import sys

args = sys.argv[1:]
if args and args[0] in ("build", "install"):
    env = os.environ.copy()
    env["PATH"] = env["LIBMIHOMO_REAL_PATH"]
    flags = shlex.split(env.get("LIBMIHOMO_GARBLE_FLAGS", ""))
    garble = env["LIBMIHOMO_GARBLE_BIN"]
    os.execvpe(garble, [garble, *flags, *args], env)

real_go = os.environ["LIBMIHOMO_REAL_GO"]
os.execvpe(real_go, [real_go, *args], os.environ)
"""


def parse_garble_flags(value: str | None) -> list[str]:
    return shlex.split(value or "")


def available_slices() -> set[str]:
    """Return build target names with both platform metadata and a binary."""
    try:
        with (XCFRAMEWORK_PATH / "Info.plist").open("rb") as plist:
            metadata = plistlib.load(plist)
    except (OSError, plistlib.InvalidFileException, ExpatError):
        return set()

    libraries = metadata.get("AvailableLibraries") if isinstance(metadata, dict) else None
    if not isinstance(libraries, list):
        return set()

    slices = set()
    for library in libraries:
        if not isinstance(library, dict):
            continue
        identifier = library.get("LibraryIdentifier")
        binary = library.get("BinaryPath")
        if not isinstance(identifier, str) or not isinstance(binary, str):
            continue
        if not identifier or not binary or not (XCFRAMEWORK_PATH / identifier / binary).is_file():
            continue
        match library.get("SupportedPlatform"), library.get("SupportedPlatformVariant"):
            case "ios", "simulator":
                slices.add("sim")
            case "ios", None:
                slices.add("device")
            case "macos", None:
                slices.add("macos")
    return slices


def has_macos_slice() -> bool:
    return "macos" in available_slices()


def _git(*args: str) -> str | None:
    return capture(["git", "-C", str(MIHOMO_DIR), *args])


def is_initialized() -> bool:
    return (MIHOMO_DIR / "go.mod").is_file()


def initialize() -> None:
    if not is_initialized():
        print("==> Initializing mihomo submodule", flush=True)
        run(["git", "submodule", "update", "--init", "--recursive", "mihomo"], cwd=ROOT)
        return

    print(f"==> mihomo submodule already initialized ({_head_short()})", flush=True)


def _require_initialized() -> None:
    if is_initialized():
        return
    raise BuildError(
        "mihomo submodule is not initialized\n"
        "  run: python3 build.py core init",
        exit_code=2,
    )


def _head_short() -> str:
    return _git("rev-parse", "--short=12", "HEAD") or "unknown"


def install_tools() -> None:
    _require_initialized()
    go = require("go")
    module = "golang.org/x/mobile"
    version = run(
        [go, "list", "-m", "-f", "{{.Version}}", module], cwd=LIBMIHOMO_DIR, capture=True
    ).stdout.strip()
    if not version:
        raise BuildError(f"could not determine the {module} version in libmihomo/go.mod")
    run(
        [go, "install", f"{module}/cmd/gomobile@{version}", f"{module}/cmd/gobind@{version}"],
        cwd=LIBMIHOMO_DIR,
    )


def _fetch() -> None:
    initialize()
    print("==> Fetching mihomo refs from origin", flush=True)
    run(["git", "-C", str(MIHOMO_DIR), "fetch", "--tags", "--force", "origin"])


def _checkout_and_build(target: str) -> str:
    run(["git", "-C", str(MIHOMO_DIR), "checkout", "--detach", target])
    commit = _head_short()
    subject = _git("log", "-1", "--format=%s") or ""
    print(f"    now at {commit} ({subject})", flush=True)
    build(target="all")
    return commit


def upgrade() -> None:
    _fetch()
    commit = _checkout_and_build("origin/Meta")
    print(
        "\nMihomo upgraded to origin/Meta. Commit the new pointer with:\n"
        f'  git add mihomo && git commit -m "Bump mihomo to {commit}"',
        flush=True,
    )


def checkout(ref: str) -> None:
    ref = ref.strip()
    if not ref:
        raise BuildError("REF is required", exit_code=2)

    _fetch()
    print(f"==> Checking out {ref}", flush=True)
    local_commit = _git("rev-parse", "--verify", "--quiet", f"{ref}^{{commit}}")
    remote_commit = _git("rev-parse", "--verify", "--quiet", f"origin/{ref}^{{commit}}")
    if not local_commit and not remote_commit:
        raise BuildError(f"'{ref}' does not resolve to a commit in mihomo/")

    is_remote_branch = git_succeeds(
        MIHOMO_DIR, "rev-parse", "--verify", "--quiet", f"refs/remotes/origin/{ref}"
    )
    is_tag = git_succeeds(
        MIHOMO_DIR, "rev-parse", "--verify", "--quiet", f"refs/tags/{ref}"
    )
    target = f"origin/{ref}" if is_remote_branch and not is_tag else ref
    commit = _checkout_and_build(target)
    print(
        f"\nMihomo pinned to {ref}. Commit the new pointer with:\n"
        f'  git add mihomo && git commit -m "Pin mihomo to {commit} ({ref})"',
        flush=True,
    )


@contextmanager
def _bind_environment(
    base_env: Mapping[str, str],
    *,
    go: str,
    obfuscate: bool,
    garble_flags: str | None,
) -> Iterator[Mapping[str, str]]:
    if not obfuscate:
        yield base_env
        return

    garble_bin = require("garble", hint="install with: go install mvdan.cc/garble@master")
    if garble_flags is None:
        garble_flags = base_env.get("LIBMIHOMO_GARBLE_FLAGS", "")
    version = run([garble_bin, "version"], capture=True, check=False, quiet=True)
    lines = (version.stdout or "").splitlines()
    suffix = f" ({lines[0]})" if lines else ""
    print(f"==> Obfuscated build via garble{suffix}", flush=True)
    print(f"    GARBLE_FLAGS={garble_flags}", flush=True)

    real_path = base_env.get("PATH", "")
    with tempfile.TemporaryDirectory(prefix="libmihomo-shim-") as shim_dir:
        shim = Path(shim_dir) / "go"
        shim.write_text(_GARBLE_SHIM, encoding="utf-8")
        shim.chmod(0o755)

        env = dict(base_env)
        env["LIBMIHOMO_REAL_GO"] = go
        env["LIBMIHOMO_GARBLE_BIN"] = garble_bin
        env["LIBMIHOMO_GARBLE_FLAGS"] = garble_flags
        env["LIBMIHOMO_REAL_PATH"] = real_path
        env["GOGARBLE"] = env.get("GOGARBLE") or DEFAULT_GOGARBLE
        env["PATH"] = os.pathsep.join([shim_dir, real_path]) if real_path else shim_dir
        print(f"    GOGARBLE={env['GOGARBLE']}", flush=True)
        yield env


def _bind_command(gomobile: str, platforms: str, info: MihomoBuildInfo) -> list[str]:
    command = [gomobile, "bind", f"-target={platforms}"]
    if "macos" in platforms.split(","):
        command.append("-macosversion=14.0")
    return [
        *command,
        f"-tags={info.build_tags}",
        "-trimpath",
        f"-ldflags={info.ldflags}",
        "-o", str(XCFRAMEWORK_PATH),
        "github.com/proxycat/libmihomo",
    ]


def build(
    *,
    target: str = "all",
    obfuscate: bool | None = None,
    garble_flags: str | None = None,
    gomobile: str | None = None,
) -> Path:
    _require_initialized()

    if target not in BUILD_TARGETS:
        raise BuildError(
            f"unknown target: {target!r}\n  expected one of: {', '.join(BUILD_TARGETS)}",
            exit_code=2,
        )

    go = require("go")
    require("git")
    gomobile_bin = require(
        "gomobile",
        override=gomobile,
        hint="install with: python3 build.py core tools",
    )
    base_env = dict(os.environ)
    if obfuscate is None:
        obfuscate = base_env.get("LIBMIHOMO_OBFUSCATE") == "1"

    run([go, "mod", "tidy"], cwd=LIBMIHOMO_DIR, env=base_env)
    XCFRAMEWORK_PATH.parent.mkdir(parents=True, exist_ok=True)
    info = mihomo_build_info(obfuscated=obfuscate)
    platforms = BUILD_TARGETS[target]
    with _bind_environment(
        base_env, go=go, obfuscate=obfuscate, garble_flags=garble_flags
    ) as env:
        print(f"==> gomobile bind target={platforms} tags={info.build_tags}", flush=True)
        print(
            f"    mihomo {info.version} ({info.mihomo_commit}) built {info.build_time}",
            flush=True,
        )
        run(_bind_command(gomobile_bin, platforms, info), cwd=LIBMIHOMO_DIR, env=env)

    size = _tree_size(XCFRAMEWORK_PATH)
    print(f"==> Built {XCFRAMEWORK_PATH}", flush=True)
    print(f"{_human_size(size)}\t{XCFRAMEWORK_PATH}", flush=True)
    return XCFRAMEWORK_PATH


def _tree_size(path: Path) -> int:
    if not path.exists():
        return 0
    return sum(file.stat().st_size for file in path.rglob("*") if file.is_file())


def _human_size(size: int) -> str:
    value = float(size)
    for unit in ("B", "KiB", "MiB", "GiB", "TiB"):
        if value < 1024 or unit == "TiB":
            return f"{value:.1f} {unit}" if unit != "B" else f"{int(value)} B"
        value /= 1024
    return f"{size} B"
