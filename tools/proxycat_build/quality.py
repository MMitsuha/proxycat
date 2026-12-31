"""Source checks, dependency management and local CI for ProxyCat."""

from __future__ import annotations

import json
import re
import shutil
from pathlib import Path

from . import changelog, meow, workflows, xcode
from .config import (
    BUILD_DIR, GEO_DIR, LIBMEOW_DIR, ROOT, UI_DIR, XCFRAMEWORK_PATH,
    BuildError, absolute_path, add_derived_data, human_size,
)
from .process import capture, require, run

_SOURCES = {
    "swift": (".swift", {"ApplicationLibrary", "Library", "Pcat", "PcatControl",
                         "PcatExtension", "PcatWidget", "Tests", "tools"}),
    "python": (".py", {"build.py", "tools", "site", "docs"}),
    "rust": (".rs", {"libmeow"}),
}
_EXCLUDED = {"build", "DerivedData", "vendor", "target", "Generated", "Goldens", ".build", ".venv"}
_GENERATED = (".pb.swift", ".generated.swift", "_pb2.py", "_pb2_grpc.py")


def _sources(language: str) -> dict[str, list[str]]:
    selected = {key: [] for key in _SOURCES if language in ("all", key)}
    # Git's index excludes untracked output and never descends into a gitlink.
    listing = run(["git", "ls-files", "--cached", "-z"], cwd=ROOT, capture=True, quiet=True)
    for name in listing.stdout.split("\0"):
        path = Path(name)
        if not name or _EXCLUDED.intersection(path.parts) or name.endswith(_GENERATED):
            continue
        for key, paths in selected.items():
            suffix, roots = _SOURCES[key]
            if path.suffix != suffix or path.parts[0] not in roots:
                continue
            source = ROOT / path
            # Tracked files can have been deleted or replaced by a symlink locally.
            if source.is_file() and source.resolve() == source:
                paths.append(name)
    return {key: paths for key, paths in selected.items() if paths}


def _formatter(language: str) -> str:
    if language == "swift":
        tool = shutil.which("swift-format")
        if not tool and shutil.which("xcrun"):
            tool = capture(["xcrun", "--find", "swift-format"])
        return require("swift-format", override=tool, hint="install Xcode or brew install swift-format")
    if language == "python":
        return require("ruff", hint="install with: brew install ruff")
    return require("rustfmt", hint="install with: rustup component add rustfmt")


def check_sources(*, language: str = "all", formatting: bool = False, check: bool = False) -> dict:
    sources = _sources(language)
    if not sources:
        raise BuildError(f"no tracked source files found for {language}")
    # Resolve every required tool before the first in-place edit.
    tools = {key: _formatter(key) for key in sources}
    write = formatting and not check
    flags = {
        "swift": ["format", "--in-place"] if write else ["lint", "--strict"],
        "python": (["format", "--no-cache"] + ([] if write else ["--check"])
                   if formatting else ["check", "--no-cache", "--no-fix"]),
        "rust": ["--edition", "2021", "--config", "skip_children=true", *([] if write else ["--check"])],
    }
    failures = []
    for key, paths in sources.items():
        print(f"==> {'Formatting' if write else 'Checking'} {len(paths)} {key} source files")
        result = run([tools[key], *flags[key], *paths], cwd=ROOT, check=False)
        if result.returncode:
            failures.append(key)
    if failures:
        raise BuildError(f"source checks failed: {', '.join(failures)}")
    return {key: len(paths) for key, paths in sources.items()}


def _requirements(*, offline: bool) -> dict[str, str]:
    # Apple-only dependencies (e.g. oslog) matter here. Do not request downloads
    # for unrelated platforms when inspecting a warm Apple build offline.
    command = [require("cargo"), "metadata", "--locked", "--format-version", "1",
               "--filter-platform", "aarch64-apple-darwin", "--filter-platform", "aarch64-apple-ios"]
    if offline:
        command.append("--offline")
    result = run(command, cwd=LIBMEOW_DIR, capture=True)
    try:
        data = json.loads(result.stdout)
        graph = data["resolve"]
        root = next(node for node in graph["nodes"] if node["id"] == graph["root"])
        direct = set(root["dependencies"])
        return {
            package["name"]: package["version"] for package in data["packages"]
            if package["id"] in direct and package["source"] is not None
        }
    except (ValueError, KeyError, TypeError, StopIteration) as error:
        raise BuildError(f"invalid libmeow Cargo metadata: {error}") from error


def deps_check(*, outdated: bool = False) -> dict:
    revision = meow.verify_pin()
    modules = _requirements(offline=not outdated)
    print(f"meow-rs  {revision}")
    updates = {}
    if outdated and modules:
        # Cargo reports candidate lockfile changes on stderr. Never write them during a check.
        result = run([require("cargo"), "update", "--dry-run", "--color", "never"],
                     cwd=LIBMEOW_DIR, capture=True)
        for name, old, new in re.findall(r"Updating (\S+) v(\S+) -> v(\S+)", result.stderr):
            if modules.get(name) == old:
                updates[name] = new
    for name, version in modules.items():
        update = f" -> {updates[name]}" if name in updates else ""
        print(f"{name}  {version}{update}")
    return {"meow-rs": revision, "modules": modules, "updates": updates}


def deps_update(*, dependency: str) -> dict:
    if dependency == "meow-rs":
        meow.upgrade()
    else:
        module, _, version = dependency.partition("@")
        if (not re.fullmatch(r"[a-zA-Z0-9_][a-zA-Z0-9_-]*", module)
                or not re.fullmatch(r"latest|[0-9]+\.[0-9]+\.[0-9]+(?:[-+][a-zA-Z0-9.+-]+)?", version)):
            raise BuildError("specify meow-rs or a direct crate@version", exit_code=2)
        meow.verify_pin()
        modules = _requirements(offline=False)
        if module not in modules:
            raise BuildError(f"not a direct libmeow dependency: {module}", exit_code=2)
        # Identify the direct package even when the same crate has several locked versions.
        command = [require("cargo"), "update", "-p", f"{module}@{modules[module]}"]
        if version != "latest":
            command.extend(["--precise", version])
        run(command, cwd=LIBMEOW_DIR)
    print(f"==> Updated {dependency}. Review the dependency changes before committing.")
    return {"dependency": dependency}


def _products() -> list[Path]:
    paths = [XCFRAMEWORK_PATH, GEO_DIR, UI_DIR]
    paths.extend(sorted(BUILD_DIR.glob("*/Build/Products/*/ProxyCat.app")))
    paths.extend(sorted((BUILD_DIR / "archives").glob("*.xcarchive")))
    for suffix in ("ipa", "dmg", "pkg"):
        paths.extend(sorted((BUILD_DIR / "exports").rglob(f"*.{suffix}")))
    return [path for path in paths if path.exists() and not path.is_symlink()]


def size(*, paths: list[Path] | None = None, top: int = 0) -> list[dict]:
    if top < 0:
        raise BuildError("--top must be non-negative", exit_code=2)
    result = []
    for path in paths or _products():
        path = absolute_path(path)
        if path.is_symlink() or not (path.is_dir() or path.is_file()):
            raise BuildError(f"expected a regular file or directory: {path}")
        files = path.rglob("*") if path.is_dir() else [path]
        # Framework bundles often contain aliases to their versioned binaries.
        total = 0
        sizes = []
        for file in files:
            if file.is_symlink() or not file.is_file():
                continue
            length = file.stat().st_size
            total += length
            if top and file != path:
                sizes.append((length, file))
        print(f"{human_size(total):>12}  {path}")
        largest = []
        for length, file in sorted(sizes, reverse=True)[:top]:
            print(f"  {human_size(length):>12}  {file.relative_to(path)}")
            largest.append({"path": str(file), "bytes": length})
        result.append({"path": str(path), "bytes": total, "largest": largest})
    if not result:
        print("No build products found. Pass a path to inspect a specific artifact.")
    return result


def ci(
    *, skip_tests: bool = False, lint: bool = False, swift: str = "macos",
    destination: str | None = None, derived_data: Path | None = None,
) -> dict:
    if destination and swift != "sim":
        raise BuildError("--destination requires --swift sim", exit_code=2)
    print("==> Checking staged and unstaged changes, version and changelog")
    run(["git", "diff", "--check"], cwd=ROOT)
    run(["git", "diff", "--cached", "--check"], cwd=ROOT)
    version = changelog.read_version(ROOT)
    changelog.notes(root=ROOT)
    result = {"version": version, "tests": []}
    if lint:
        result["lint"] = check_sources()
    if not skip_tests:
        workflows.test_rust()
        workflows.test_python()
        xcode.test(
            simulator=swift == "sim", ui=False, destination=destination,
            derived_data=absolute_path(derived_data) if derived_data else None,
        )
        result["tests"] = ["rust", "python", swift]
    print("Local checks passed." if not skip_tests else "Local checks passed. Tests skipped.")
    return result


def register(add, commands) -> None:
    lint = add("lint", "Check tracked Swift, Python and Rust sources without editing", check_sources)
    fmt = add("format", "Format tracked Swift, Python and Rust sources in place", check_sources,
              formatting=True)
    for parser in (lint, fmt):
        parser.add_argument("language", nargs="?", choices=("all", *_SOURCES), default="all")
    fmt.add_argument("--check", action="store_true", help="report differences without editing")

    deps = commands(add("deps", "Inspect and update dependencies"), "action")
    check = deps("check", "List the meow-rs revision and locked direct crate versions", deps_check)
    check.add_argument("--outdated", action="store_true", help="query compatible Cargo updates online")
    update = deps("update", "Update meow-rs or one direct Rust crate", deps_update)
    update.add_argument("dependency", metavar="meow-rs|CRATE@VERSION",
                        help="meow-rs checks out origin/main. Crate examples: serde@latest or serde@1.0.228")

    report = add("size", "Measure build products and bundled resources", size)
    report.add_argument("paths", nargs="*", type=Path, help="specific files or directories to inspect")
    report.add_argument("--top", type=int, default=0, help="also show the N largest files per directory")

    local = add("ci", "Check Git changes, VERSION and CHANGELOG.md and run Rust, Python and Swift tests", ci)
    local.add_argument("--skip-tests", action="store_true", help="run project checks only")
    local.add_argument("--lint", action="store_true", help="also run the source linters")
    local.add_argument("--swift", choices=("macos", "sim"), default="macos", help="Library test platform")
    local.add_argument("--destination", help="xcodebuild destination for --swift sim")
    add_derived_data(local)
