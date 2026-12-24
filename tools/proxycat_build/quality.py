"""Source checks, dependency management and local CI for ProxyCat."""

from __future__ import annotations

import json
import re
import shutil
import tempfile
from pathlib import Path

from . import mihomo, release, workflows, xcode
from .config import (
    BUILD_DIR,
    GEO_DIR,
    LIBMIHOMO_DIR,
    MIHOMO_DIR,
    ROOT,
    UI_DIR,
    XCFRAMEWORK_PATH,
    BuildError,
    absolute_path,
)
from .process import capture, require, run

_SOURCES = {
    "swift": (".swift", {"ApplicationLibrary", "Library", "Pcat", "PcatControl",
                         "PcatExtension", "PcatWidget", "Tests", "tools"}),
    "python": (".py", {"build.py", "tools", "site", "docs"}),
    "go": (".go", {"libmihomo"}),
}
_EXCLUDED = {"build", "DerivedData", "vendor", "Generated", "Goldens", ".build", ".venv"}
_GENERATED = (".pb.go", ".pb.swift", ".generated.swift", "_pb2.py", "_pb2_grpc.py")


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
    return require("gofmt", hint="install the Go toolchain")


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
        "go": ["-w" if write else "-l"],
    }
    failures = []
    for key, paths in sources.items():
        print(f"==> {'Formatting' if write else 'Checking'} {len(paths)} {key} source files")
        # gofmt -l reports changes on stdout and still exits successfully.
        listing = key == "go" and not write
        result = run([tools[key], *flags[key], *paths], cwd=ROOT, check=False, capture=listing)
        if listing:
            print(result.stdout, end="")
            print(result.stderr, end="")
        if result.returncode or (listing and result.stdout.strip()):
            failures.append(key)
    if failures:
        raise BuildError(f"source checks failed: {', '.join(failures)}")
    return {key: len(paths) for key, paths in sources.items()}


def _requirements() -> dict[str, str]:
    result = run([require("go"), "mod", "edit", "-json"], cwd=LIBMIHOMO_DIR, capture=True)
    try:
        return {
            entry["Path"]: entry["Version"]
            for entry in json.loads(result.stdout)["Require"]
            if not entry.get("Indirect") and entry["Path"] != "github.com/metacubex/mihomo"
        }
    except (ValueError, KeyError, TypeError, AttributeError) as error:
        raise BuildError(f"invalid libmihomo module metadata: {error}") from error


def deps_check(*, outdated: bool = False) -> dict:
    if not mihomo.is_initialized():
        raise BuildError("missing mihomo submodule. Run: python3 build.py core init")
    modules = _requirements()
    revision = run(["git", "rev-parse", "HEAD"], cwd=MIHOMO_DIR, capture=True).stdout.strip()
    print(f"mihomo  {revision}")
    updates = {}
    if outdated and modules:
        # Even read-only module resolution may populate go.sum. Keep it isolated.
        with tempfile.TemporaryDirectory() as folder:
            modfile = Path(folder) / "check.mod"
            shutil.copyfile(LIBMIHOMO_DIR / "go.mod", modfile)
            shutil.copyfile(LIBMIHOMO_DIR / "go.sum", modfile.with_suffix(".sum"))
            result = run(
                [require("go"), "list", "-m", "-u", "-mod=readonly", f"-modfile={modfile}",
                 "-f", "{{if .Update}}{{.Path}} {{.Update.Version}}{{end}}", *modules],
                cwd=LIBMIHOMO_DIR, capture=True,
            )
            updates = dict(line.split() for line in result.stdout.splitlines() if line.strip())
    for name, version in modules.items():
        update = f" -> {updates[name]}" if name in updates else ""
        print(f"{name}  {version}{update}")
    return {"mihomo": revision, "modules": modules, "updates": updates}


def deps_update(*, dependency: str) -> dict:
    if dependency == "mihomo":
        if mihomo.is_initialized() and run(
            ["git", "status", "--porcelain"], cwd=MIHOMO_DIR, capture=True,
        ).stdout.strip():
            raise BuildError("mihomo has local changes. Save them before updating")
        mihomo.upgrade()
    else:
        module, _, version = dependency.partition("@")
        if (not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9._+-]*", version)
                or version == "none" or module.startswith("-")):
            raise BuildError("specify mihomo or a direct Go module@version", exit_code=2)
        if module not in _requirements():
            raise BuildError(f"not a direct libmihomo dependency: {module}", exit_code=2)
        run([require("go"), "get", dependency], cwd=LIBMIHOMO_DIR)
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
        print(f"{mihomo._human_size(total):>12}  {path}")
        largest = []
        for length, file in sorted(sizes, reverse=True)[:top]:
            print(f"  {mihomo._human_size(length):>12}  {file.relative_to(path)}")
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
    version = release._version()
    release.notes()
    result = {"version": version, "tests": []}
    if lint:
        result["lint"] = check_sources()
    if not skip_tests:
        workflows.test_go()
        workflows.test_python()
        xcode.test(
            simulator=swift == "sim", ui=False, destination=destination,
            derived_data=absolute_path(derived_data) if derived_data else None,
        )
        result["tests"] = ["go", "python", swift]
    print("Local checks passed." if not skip_tests else "Local checks passed. Tests skipped.")
    return result


def register(add, commands) -> None:
    lint = add("lint", "Check tracked Swift, Python and Go sources without editing", check_sources)
    fmt = add("format", "Format tracked Swift, Python and Go sources in place", check_sources,
              formatting=True)
    for parser in (lint, fmt):
        parser.add_argument("language", nargs="?", choices=("all", *_SOURCES), default="all")
    fmt.add_argument("--check", action="store_true", help="report differences without editing")

    deps = commands(add("deps", "Inspect and update dependencies"), "action")
    check = deps("check", "List the mihomo revision and direct Go module versions", deps_check)
    check.add_argument("--outdated", action="store_true", help="query available Go module updates online")
    update = deps("update", "Update mihomo or one direct Go dependency", deps_update)
    update.add_argument("dependency", metavar="mihomo|MODULE@VERSION",
                        help="mihomo updates to origin/Meta and rebuilds the core. Go example: golang.org/x/net@latest")

    report = add("size", "Measure build products and bundled resources", size)
    report.add_argument("paths", nargs="*", type=Path, help="specific files or directories to inspect")
    report.add_argument("--top", type=int, default=0, help="also show the N largest files per directory")

    local = add("ci", "Check Git changes, VERSION and CHANGELOG.md and run Go, Python and Swift tests", ci)
    local.add_argument("--skip-tests", action="store_true", help="run project checks only")
    local.add_argument("--lint", action="store_true", help="also run the source linters")
    local.add_argument("--swift", choices=("macos", "sim"), default="macos", help="Library test platform")
    local.add_argument("--destination", help="xcodebuild destination for --swift sim")
    local.add_argument("--derived-data", type=Path, help="Xcode DerivedData directory")
