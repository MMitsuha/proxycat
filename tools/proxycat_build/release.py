"""Independent version, changelog, Git tag and GitHub release operations."""

from __future__ import annotations

import os
import re
import tempfile
from dataclasses import dataclass
from datetime import date
from pathlib import Path

from . import github_packages, project, versions, workflows, xcode
from .config import ROOT, BuildError, absolute_path
from .process import require, run

_NUMBER = r"(?:0|[1-9][0-9]*)"
_VERSION = rf"{_NUMBER}\.{_NUMBER}\.{_NUMBER}"
_UNRELEASED = "未发布"


def _parts(value: str) -> tuple[int, ...]:
    if not re.fullmatch(_VERSION, value):
        raise BuildError(f"expected a version in X.Y.Z form, got {value!r}", exit_code=2)
    return tuple(map(int, value.split(".")))


def _read(path: Path) -> str:
    if path.is_symlink() or not path.is_file():
        raise BuildError(f"expected a regular file: {path}")
    try:
        # Keep historical changelog bytes, including CRLF and trailing spaces.
        return path.read_bytes().decode("utf-8")
    except (OSError, UnicodeError) as error:
        raise BuildError(f"cannot read {path}: {error}") from error


def _version() -> str:
    value = _read(ROOT / "VERSION").strip()
    _parts(value)
    return value


def _update(changes: dict[Path, str], *, regenerate: bool = False) -> None:
    """Stage replacements beside the originals and restore them if XcodeGen fails."""
    try:
        with tempfile.TemporaryDirectory(dir=ROOT) as directory:
            staged = Path(directory)
            backups = {}
            for path, text in changes.items():
                previous = staged / (path.name + ".old")
                previous.write_bytes(_read(path).encode("utf-8"))
                replacement = staged / path.name
                replacement.write_bytes(text.encode("utf-8"))
                for file in (previous, replacement):
                    file.chmod(path.stat().st_mode)
            try:
                for path in changes:
                    (staged / path.name).replace(path)
                    backups[path] = staged / (path.name + ".old")
                if regenerate:
                    project.generate(recreate=True)
            except BaseException as failure:
                conflicts = []
                for path, previous in backups.items():
                    try:
                        if _read(path) != changes[path]:
                            conflicts.append(path.name)
                        else:
                            previous.replace(path)
                    except (BuildError, OSError):
                        conflicts.append(path.name)
                if conflicts:
                    raise BuildError(
                        f"{failure}. Check these files after incomplete rollback: {', '.join(conflicts)}"
                    ) from failure
                raise
    except OSError as error:
        raise BuildError(f"could not update release files: {error}") from error


def set_version(*, version: str) -> dict:
    _parts(version)
    _update({ROOT / "VERSION": version + "\n"})
    print(f"VERSION set to {version}. Run 'python3 build.py project' to regenerate the project.")
    return {"version": version}


def bump(*, part: str) -> dict:
    components = list(_parts(_version()))
    index = ("major", "minor", "patch").index(part)
    components[index] += 1
    components[index + 1:] = [0] * (2 - index)
    return set_version(version=".".join(map(str, components)))


def _check_online(*, platform: str) -> dict:
    from .asc import check_version

    return check_version(platform=platform)


@dataclass(frozen=True)
class _Section:
    start: int
    end: int
    day: date | None
    body: str


def _sections(text: str) -> dict[str, _Section]:
    headings = list(re.finditer(r"^##[ \t]+([^\r\n]+)", text, re.MULTILINE))
    result = {}
    for index, heading in enumerate(headings):
        title = heading[1].strip()
        if title in (_UNRELEASED, f"[{_UNRELEASED}]"):
            version, day = _UNRELEASED, None
        else:
            match = re.fullmatch(rf"\[({_VERSION})\] - ([0-9]{{4}}-[0-9]{{2}}-[0-9]{{2}})", title)
            if not match:
                raise BuildError(f"invalid CHANGELOG.md heading: {title}")
            version = match[1]
            try:
                day = date.fromisoformat(match[2])
            except ValueError as error:
                raise BuildError(f"invalid CHANGELOG.md date: {title}") from error
        if version in result:
            raise BuildError(f"duplicate CHANGELOG.md section: {version}")
        end = headings[index + 1].start() if index + 1 < len(headings) else len(text)
        result[version] = _Section(heading.start(), end, day, text[heading.end():end].strip())
    if next(iter(result), None) != _UNRELEASED:
        raise BuildError("CHANGELOG.md must start with a ## [未发布] section")
    return result


def notes(version: str | None = None) -> str:
    """Return a single changelog body without its heading or adjacent releases."""
    sections = _sections(_read(ROOT / "CHANGELOG.md"))
    key = _UNRELEASED if version is None else version
    if key not in sections:
        raise BuildError(f"no CHANGELOG.md section for {key}")
    return sections[key].body


def _git(*args: str) -> str:
    return run(["git", *args], cwd=ROOT, capture=True, quiet=True).stdout.rstrip()


def _clean(*, preparing: str | None = None) -> None:
    files = ("VERSION", "CHANGELOG.md")
    paths = files if preparing else ()
    # A matching local version set/bump is already the exact intended result.
    if preparing and _read(ROOT / "VERSION") == preparing + "\n":
        paths = ("CHANGELOG.md",)
    if _git("status", "--porcelain", "--untracked-files=all", "--ignore-submodules=none",
            "--", *paths):
        target = " and ".join(paths) if paths else "working tree and index"
        raise BuildError(f"release requires a clean {target}")
    _git("ls-files", "--error-unmatch", "--", *files)


def _check_override(version: str) -> None:
    override = os.environ.get("PROXYCAT_MARKETING_VERSION", "").strip()
    if override and override != version:
        raise BuildError(f"PROXYCAT_MARKETING_VERSION conflicts with release version {version}")


def _unused_tag(version: str) -> None:
    if _git("tag", "--list", version):
        raise BuildError(f"local tag {version} already exists")


def check(*, skip_tests: bool = False, team: str | None = None) -> dict:
    _clean()
    modules = _git("submodule", "status", "--recursive").splitlines()
    if (not any(re.match(r"^ [a-f0-9]+ mihomo(?: |$)", line) for line in modules)
            or any(not line.startswith(" ") for line in modules)):
        raise BuildError("initialize and check out the pinned submodules before release")
    version = _version()
    _check_override(version)
    build = versions.build_number(root=ROOT)
    if not re.fullmatch(r"[1-9][0-9]*", build):
        raise BuildError(f"invalid build number: {build!r}")
    _sections(_read(ROOT / "CHANGELOG.md"))
    print(f"==> Clean checkout, pinned submodules, version {version} (build {build})")
    from .signing import doctor

    signing = doctor(team=team, strict=True)
    if not skip_tests:
        workflows.test_go()
        workflows.test_python()
        xcode.test(simulator=False, ui=False)
        _clean()
    print("Release checks passed." if not skip_tests else "Release checks passed. Tests skipped.")
    return {"version": version, "build_number": build, "signing": signing,
            "tests": "skipped" if skip_tests else "passed"}


def _validate_notes(body: str) -> None:
    groups = re.split(r"^###[ \t]+([^\r\n]+)", body, flags=re.MULTILINE)
    if groups[0].strip() or len(groups) == 1 or re.search(r"^#{1,2}(?:\s|$)", body, re.MULTILINE):
        raise BuildError("release notes must contain ### 新增 / 变更 / 修复 / 移除 groups")
    seen = set()
    for name, entries in zip(groups[1::2], groups[2::2]):
        name = name.strip()
        if name not in ("新增", "变更", "修复", "移除") or name in seen:
            raise BuildError(f"unexpected or duplicate release notes group: {name}")
        if not re.search(r"^-\s+\S", entries, re.MULTILINE):
            raise BuildError(f"missing release notes in group: {name}")
        seen.add(name)


def prepare(*, version: str, notes_file: Path | None = None) -> dict:
    target = _parts(version)
    _check_override(version)
    _clean(preparing=version)
    _unused_tag(version)
    log = ROOT / "CHANGELOG.md"
    text = _read(log)
    sections = _sections(text)
    if target < _parts(_version()) or any(
        target <= _parts(name) for name in sections if name != _UNRELEASED
    ):
        raise BuildError(f"{version} would downgrade VERSION or overlap a published release")
    draft = sections[_UNRELEASED]
    _validate_notes(draft.body)
    body = draft.body
    if notes_file:
        body = _read(notes_file.expanduser()).strip()
        _validate_notes(body)
    day = date.today().isoformat()
    entry = f"## [未发布]\n\n## [{version}] - {day}\n\n{body}\n\n"
    updated = text[:draft.start] + entry + text[draft.end:]
    _update({ROOT / "VERSION": version + "\n", log: updated}, regenerate=True)
    print(f"Prepared ProxyCat {version} for {day}. Review and commit VERSION and CHANGELOG.md.")
    return {"version": version, "date": day}


def _archive(revision: str, version: str) -> _Section:
    """Validate the Git object being tagged or published, independently of the checkout."""
    if _git("show", f"{revision}:VERSION").strip() != version:
        raise BuildError(f"committed VERSION must match tag {version}")
    sections = _sections(_git("show", f"{revision}:CHANGELOG.md"))
    if sections[_UNRELEASED].body or list(sections)[1:2] != [version]:
        raise BuildError(f"archive all pending notes as the latest release {version} before tagging")
    _validate_notes(sections[version].body)
    return sections[version]


def tag(*, version: str) -> dict:
    _parts(version)
    _clean()
    _unused_tag(version)
    head = _git("rev-parse", "--verify", "HEAD")
    if _archive(head, version).day != date.today():
        raise BuildError(f"CHANGELOG.md for {version} must be dated today")
    run(["git", "tag", "-a", version, "-m", f"ProxyCat {version}", head], cwd=ROOT, capture=True)
    print(f"Created local annotated tag {version} at {head}.")
    return {"tag": version, "commit": head}


def verify_tag(*, version: str, commit: str | None = None) -> dict:
    """Bind a release run to the pushed tag, its checkout and its prepared changelog."""
    _parts(version)
    ref = f"refs/tags/{version}"
    if _git("cat-file", "-t", ref) != "tag":
        raise BuildError(f"{version} must be an annotated tag")
    obj = _git("rev-parse", "--verify", ref)
    head = _git("rev-parse", "--verify", "HEAD")
    if _git("rev-parse", "--verify", f"{obj}^{{commit}}") != head or (
        commit is not None and commit not in (obj, head)
    ):
        raise BuildError(f"{ref} does not match the checked out release commit")
    section = _archive(obj, version)
    day = _git("for-each-ref", "--format=%(taggerdate:short)", ref)
    if section.day.isoformat() != day:
        raise BuildError(f"CHANGELOG.md for {version} must be dated {day}")
    print(f"Verified ProxyCat {version} at {head}")
    return {"tag": version, "commit": head, "object": obj}


def package(*, output: Path | None = None) -> list[Path]:
    version = _version()
    _check_override(version)
    return github_packages.build(version, output=output)


def _packages(assets: list[Path]) -> list[Path]:
    packages = []
    names = set()
    for value in assets:
        path = absolute_path(value)
        # gh interprets globs and "file#label" itself, even without a shell.
        if (any(char in str(path) for char in "*?[]#\\")
                or not re.fullmatch(r"(?:ProxyCat|Pcat)(?:[-_.][A-Za-z0-9]+)*\.(?:ipa|pkg|dmg)",
                                    path.name)
                or path.is_symlink() or not path.is_file() or not path.stat().st_size):
            raise BuildError(f"expected a nonempty ProxyCat IPA, PKG or DMG file: {path}")
        name = path.name.casefold()
        if name in names:
            raise BuildError(f"duplicate release asset name: {path.name}")
        names.add(name)
        packages.append(path)
    return packages


def _github_repo() -> str:
    # Pin API requests and creation to the same origin, independent of GH_REPO.
    remote = _git("remote", "get-url", "origin")
    match = re.fullmatch(
        r"(?:https://github\.com/|git@github\.com:|ssh://git@github\.com/)"
        r"([A-Za-z0-9-]+/[A-Za-z0-9_.-]+?)(?:\.git)?/?", remote,
    )
    if not match:
        raise BuildError("release github requires a GitHub.com HTTPS or SSH origin")
    return match[1]


def github(
    *, version: str | None = None, assets: list[Path] | None = None,
    packages_dir: Path | None = None, notes_file: Path | None = None, draft: bool = False,
) -> dict:
    if version is None:
        version = _version()
    _parts(version)
    if packages_dir is not None:
        packages = _packages(list(github_packages.paths(packages_dir, version)))
        local = verify_tag(version=version)["object"]
    else:
        packages = _packages(assets or [])
        local = _git("rev-parse", "--verify", f"refs/tags/{version}^{{tag}}")
    archived = _archive(local, version)
    body = _read(notes_file.expanduser()).strip() if notes_file else archived.body
    if not body:
        raise BuildError("empty GitHub release notes")
    if packages_dir is not None:
        body = github_packages.notes(body, packages)
    repo = _github_repo()
    gh = require("gh", hint="install and authenticate the GitHub CLI")
    api = [gh, "api", "--hostname", "github.com"]
    remote = run(
        [*api, f"repos/{repo}/git/ref/tags/{version}", "--jq", ".object.sha"],
        cwd=ROOT, capture=True, quiet=True,
    ).stdout.strip()
    if remote != local:
        raise BuildError(f"remote tag {version} does not match the local annotated tag")
    existing = run(
        [*api, f"repos/{repo}/releases", "--paginate", "--jq", ".[].tag_name"],
        cwd=ROOT, capture=True, quiet=True,
    ).stdout.splitlines()
    if version in existing:
        raise BuildError(f"GitHub release or draft {version} already exists")
    with tempfile.TemporaryDirectory() as directory:
        source = Path(directory) / "notes.md"
        source.write_text(body + "\n", encoding="utf-8")
        command = [gh, "release", "create", version, "--repo", f"github.com/{repo}",
                   "--verify-tag", "--title", f"ProxyCat {version}", "--notes-file", source]
        if draft:
            command.append("--draft")
        url = run([*command, *packages], cwd=ROOT, capture=True).stdout.strip()
    print(url)
    return {"version": version, "url": url, "draft": draft, "assets": list(map(str, packages))}


def register(add, commands) -> None:
    version = add("version", "Show or update the app version", versions.print_version)
    # Optional subcommands share the top-level 'command' destination.
    actions = commands(version)
    version.set_defaults(command="version")
    change = actions("set", "Write X.Y.Z to VERSION", set_version, command="version")
    change.add_argument("version", metavar="X.Y.Z")
    increment = actions("bump", "Increment one component of VERSION", bump, command="version")
    increment.add_argument("part", choices=("patch", "minor", "major"))
    online = actions("check", "Check App Store Connect for conflicts", _check_online, command="version")
    online.add_argument("--platform", choices=("ios", "macos"), default="ios")

    group = commands(add("release", "Check, prepare or publish a ProxyCat release"), "action")
    checks = group("check", "Check checkout, versions, signing, extensions and tests", check)
    checks.add_argument("--team", help="Apple team ID (default: $XCODE_DEVELOPMENT_TEAM)")
    checks.add_argument("--skip-tests", action="store_true", help="skip Go, Python and Swift tests")
    prep = group("prepare", "Archive pending notes, update VERSION and regenerate Xcode", prepare)
    prep.add_argument("version", metavar="X.Y.Z")
    prep.add_argument("--notes-file", type=Path, help="curated Markdown groups for the new release")
    group("tag", "Create a local annotated tag on the prepared commit", tag).add_argument(
        "version", metavar="X.Y.Z"
    )
    verify = group("verify-tag", "Check the annotated tag, checkout, VERSION and changelog", verify_tag)
    verify.add_argument("version", metavar="X.Y.Z")
    verify.add_argument("--commit", help="expected push commit or annotated tag object ID")
    pair = group("package", "Build the unsigned iOS IPA and the macOS preview DMG", package)
    pair.add_argument("--output", type=Path, help="new directory (default: build/github/VERSION)")
    publish = group("github", "Create a GitHub release from an existing pushed tag", github)
    publish.add_argument("--version", metavar="X.Y.Z", help="tag to release (default: VERSION)")
    files = publish.add_mutually_exclusive_group()
    files.add_argument("--asset", dest="assets", action="append", type=Path, metavar="FILE",
                       help="attach one ProxyCat IPA, PKG or DMG (repeatable, default: none)")
    files.add_argument("--packages", dest="packages_dir", type=Path, metavar="DIR",
                       help="publish both release package files with limitations and SHA-256 hashes")
    publish.add_argument("--notes-file", type=Path, help="override the tagged CHANGELOG.md notes")
    publish.add_argument("--draft", action="store_true", help="save as an unpublished draft")
