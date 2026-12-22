"""Create signed Xcode archives and export ProxyCat distribution artifacts."""

from __future__ import annotations

import os
import plistlib
import re
import shutil
import tempfile
from collections.abc import Sequence
from datetime import datetime, timezone
from pathlib import Path
from xml.parsers.expat import ExpatError

from . import mihomo, project, versions
from .config import (
    BUILD_DIR,
    DEFAULT_DEVICE_DESTINATION,
    DEFAULT_SCHEME,
    ROOT,
    XCODEPROJ_PATH,
    BuildError,
)
from .process import require, run

PLATFORMS = {"ios": DEFAULT_DEVICE_DESTINATION, "macos": "generic/platform=macOS"}
BUNDLE_ID = "io.proxycat.Pcat"
_IPA_METHODS = ("app-store-connect", "ad-hoc", "development")
_METHODS = {"ad-hoc": "release-testing", "development": "debugging"}
_ARCHIVE_NAME = re.compile(
    r"ProxyCat-(ios|macos)-[0-9.]+-[0-9.]+-\d{8}T\d{12}Z\.xcarchive"
)


def _path(path: Path) -> Path:
    return Path(path).expanduser().absolute()


def _read_plist(path: Path) -> dict:
    try:
        with path.open("rb") as plist:
            data = plistlib.load(plist)
    except (OSError, ValueError, plistlib.InvalidFileException, ExpatError) as error:
        raise BuildError(f"could not read {path}: {error}") from error
    if not isinstance(data, dict):
        raise BuildError(f"invalid property list: {path}")
    return data


def archive_info(path: Path) -> dict:
    """Read the actual installed app, including the platform omitted by some archives."""
    path = _path(path)
    metadata = _read_plist(path / "Info.plist")
    properties = metadata.get("ApplicationProperties")
    if not isinstance(properties, dict):
        raise BuildError(f"not an application archive: {path}")
    relative = properties.get("ApplicationPath")
    if not isinstance(relative, str) or not relative.endswith(".app"):
        raise BuildError(f"missing ApplicationPath in {path}")
    app = path / "Products" / relative
    if (app.parent != path / "Products/Applications"
            or not app.resolve().is_relative_to(path.resolve())):
        raise BuildError(f"invalid application path in {path}")
    mac = (app / "Contents/Info.plist").is_file()
    info = _read_plist(app / ("Contents/Info.plist" if mac else "Info.plist"))
    platform = "macos" if mac else "ios"
    sdk = "macosx" if mac else "iphoneos"
    supported = info.get("CFBundleSupportedPlatforms", [sdk])
    if (str(info.get("DTPlatformName", sdk)).lower() != sdk or not isinstance(supported, list)
            or sdk not in [str(p).lower() for p in supported]):
        raise BuildError(f"unsupported device platform in {app}")

    created = metadata.get("CreationDate")
    if not isinstance(created, datetime):
        created = datetime.fromtimestamp(path.stat().st_mtime, timezone.utc)
    result = {"path": str(path), "app": str(app), "platform": platform,
              "team": properties.get("Team") or None,
              "created_at": created.replace(tzinfo=timezone.utc).isoformat()}
    for name, key in (("bundle_id", "CFBundleIdentifier"), ("version", "CFBundleShortVersionString"),
                      ("build_number", "CFBundleVersion")):
        value = info.get(key, properties.get(key))
        if not value or str(properties.get(key, value)) != str(value):
            raise BuildError(f"missing or inconsistent {key} in {path}")
        result[name] = str(value)
    return result


def _archives(platform: str | None, output: Path | None) -> list[dict]:
    root = _path(output or BUILD_DIR / "archives")
    found = []
    for path in root.glob("*.xcarchive"):
        if path.is_symlink() or not path.is_dir():
            continue
        try:
            item = archive_info(path)
        except BuildError:
            continue  # Leave partial and unrelated archives alone.
        if item["bundle_id"] == BUNDLE_ID and platform in (None, item["platform"]):
            found.append(item)
    return sorted(found, key=lambda item: (item["created_at"], item["path"]), reverse=True)


def latest_archive(platform: str | None = None, *, output: Path | None = None) -> Path:
    items = _archives(platform, output)
    if not items:
        raise BuildError(f"no {platform or 'ProxyCat'} archive found, pass --archive or run "
                         f"'python3 build.py archive {platform or 'all'}'")
    return Path(items[0]["path"])


def list_archives(*, platform: str | None = None, output: Path | None = None) -> list[dict]:
    items = _archives(platform, output)
    for item in items:
        print(f"{item['created_at']}  {item['platform']}  {item['version']} "
              f"({item['build_number']})  {item['path']}")
    if not items:
        print("No ProxyCat archives found.")
    return items


def clean_archives(*, platform: str | None = None, keep: int = 0) -> list[str]:
    if keep < 0:
        raise BuildError("--keep must be non-negative", exit_code=2)
    root = BUILD_DIR / "archives"
    if BUILD_DIR.is_symlink() or root.is_symlink():
        raise BuildError(f"refusing to clean through a symbolic link: {root}")
    removed = []
    for target in ([platform] if platform else PLATFORMS):
        managed = [Path(item["path"]) for item in _archives(target, None)
                   if _ARCHIVE_NAME.fullmatch(Path(item["path"]).name)]
        for path in managed[keep:]:
            shutil.rmtree(path)
            removed.append(str(path))
            print(f"Removed {path}")
    print(f"Removed {len(removed)} archive(s).")
    return removed


def authentication_args() -> tuple[str, ...]:
    """Use the Xcode account unless a complete ASC team API key is configured."""
    keys = ("ASC_KEY_ID", "ASC_ISSUER_ID", "ASC_KEY_PATH")
    key, issuer, path = (os.environ.get(name, "").strip() for name in keys)
    if not any((key, issuer, path)):
        return ()
    if not all((key, issuer, path)):
        raise BuildError(f"set {', '.join(keys)} together", exit_code=2)
    source = _path(Path(path))
    if not source.is_file():
        raise BuildError("ASC_KEY_PATH must point to an existing private key file", exit_code=2)
    return ("-authenticationKeyPath", str(source), "-authenticationKeyID", key,
            "-authenticationKeyIssuerID", issuer)


def _xcode(arguments: list, auth: Sequence[str]) -> None:
    command = [require("xcodebuild"), *arguments, "-allowProvisioningUpdates", *auth]
    if not auth:
        run(command, cwd=ROOT)
        return
    # Xcode can echo the entire invocation, including authentication parameters.
    result = run(command, cwd=ROOT, check=False, capture=True, quiet=True)
    if result.returncode:
        details = "\n".join(line for line in f"{result.stdout}\n{result.stderr}".splitlines()
                            if "error:" in line.lower())
        for value in auth[1::2]:
            details = details.replace(str(value), "<redacted>")
        raise BuildError(f"xcodebuild failed (exit {result.returncode})\n{details[-2000:]}".strip())


def archive(
    platform: str, *, team: str | None = None, configuration: str = "Release",
    output: Path | None = None, derived_data: Path | None = None,
) -> Path:
    if platform not in PLATFORMS:
        raise BuildError(f"unsupported archive platform: {platform}", exit_code=2)
    env = versions.project_env(team=team)
    team = env["XCODE_DEVELOPMENT_TEAM"].strip()
    if not team:
        raise BuildError("archive requires --team or XCODE_DEVELOPMENT_TEAM", exit_code=2)
    version, build = env["PROXYCAT_MARKETING_VERSION"], env["PROXYCAT_BUILD_NUMBER"]
    if not all(re.fullmatch(r"\d+(?:\.\d+){0,2}", v) for v in (version, build)):
        raise BuildError("invalid marketing version or build number", exit_code=2)
    auth = authentication_args()
    root = _path(output or BUILD_DIR / "archives")
    stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%S%fZ")
    path = root / f"ProxyCat-{platform}-{version}-{build}-{stamp}.xcarchive"
    if path.exists() or path.is_symlink():
        raise BuildError(f"archive already exists: {path}")
    required = "device" if platform == "ios" else "macos"
    if required not in mihomo.available_slices():
        mihomo.initialize()
        mihomo.build(target="all")
    project.generate(team=team)
    root.mkdir(parents=True, exist_ok=True)
    options = ["-derivedDataPath", _path(derived_data)] if derived_data else []
    print(f"Archiving {platform} {version} ({build}) to {path}", flush=True)
    _xcode([
        "-project", XCODEPROJ_PATH.name, "-scheme", DEFAULT_SCHEME,
        "-configuration", configuration, "-destination", PLATFORMS[platform],
        "-archivePath", path, *options, f"DEVELOPMENT_TEAM={team}",
        f"MARKETING_VERSION={version}", f"CURRENT_PROJECT_VERSION={build}", "archive",
    ], auth)
    info = archive_info(path)
    if (info["platform"] != platform or info["bundle_id"] != BUNDLE_ID
            or info["version"] != version or info["build_number"] != build
            or info["team"] not in (None, team)):
        raise BuildError(f"unexpected archive metadata: {path}")
    print(f"Archived {path}")
    return path


def archive_all(**options) -> list[Path]:
    return [archive(platform, **options) for platform in PLATFORMS]


def _export_root(output: Path, archive: Path) -> Path:
    root = _path(output)
    if root.resolve().is_relative_to(archive.resolve()):
        raise BuildError("export --output must be outside the input archive", exit_code=2)
    return root


def _export_directory(root: Path, prefix: str) -> Path:
    # Xcode may replace the contents of -exportPath. Never give it a caller's folder.
    root.mkdir(parents=True, exist_ok=True)
    return Path(tempfile.mkdtemp(prefix=f"ProxyCat-{prefix}-", dir=root))


def export_archive(
    archive: Path, *, method: str, destination: str, output: Path, team: str | None = None,
    auth_args: Sequence[str] = (),
) -> Path:
    method = _METHODS.get(method, method)
    if method not in ("validation", "app-store-connect", "debugging", "release-testing",
                      "developer-id") or destination not in ("export", "upload"):
        raise BuildError("invalid Xcode export method or destination", exit_code=2)
    if destination == "upload" and method != "app-store-connect":
        raise BuildError("only app-store-connect supports upload", exit_code=2)
    archive = _path(archive)
    info = archive_info(archive)
    if info["bundle_id"] != BUNDLE_ID:
        raise BuildError(f"unexpected bundle identifier: {info['bundle_id']}")
    if method == "developer-id" and info["platform"] != "macos":
        raise BuildError("Developer ID requires a macOS archive")
    team = team or os.environ.get("XCODE_DEVELOPMENT_TEAM") or info["team"]
    if info["team"] and team != info["team"]:
        raise BuildError("archive and export team do not match")
    auth = auth_args or authentication_args()
    options = {
        "method": method, "destination": destination, "signingStyle": "automatic",
        "manageAppVersionAndBuildNumber": False,
    }
    if team:
        options["teamID"] = team
    directory = _export_directory(_export_root(output, archive), f"{info['platform']}-{method}")
    with tempfile.TemporaryDirectory() as temp:
        plist = Path(temp) / "ExportOptions.plist"
        plist.write_bytes(plistlib.dumps(options))
        print(f"Running Xcode {method} ({destination}) for {archive}", flush=True)
        _xcode(["-exportArchive", "-archivePath", archive, "-exportPath", directory,
                "-exportOptionsPlist", plist], auth)
    return directory


def _product(folder: Path, suffix: str) -> Path:
    matches = list(folder.glob(f"*{suffix}"))
    if len(matches) != 1:
        raise BuildError(f"expected one {suffix} in {folder}")
    return matches[0]


def export(
    kind: str, *, archive: Path | None = None, output: Path | None = None,
    team: str | None = None, method: str | None = None, platform: str | None = None,
    identity: str | None = None,
) -> Path:
    if kind != "symbols":
        platform = "ios" if kind == "ipa" else "macos"
    path = _path(archive) if archive else latest_archive(platform)
    info = archive_info(path)
    if info["bundle_id"] != BUNDLE_ID or platform not in (None, info["platform"]):
        raise BuildError(f"expected a {platform or 'ProxyCat'} archive: {path}")
    output = _export_root(output or BUILD_DIR / "exports", path)
    if kind == "symbols":
        symbols = path / "dSYMs"
        if not any(symbols.glob("*.dSYM")):
            raise BuildError(f"no dSYMs in {path}")
        result = _export_directory(output, "symbols") / f"{path.stem}-dSYMs.zip"
        run([require("ditto"), "-c", "-k", "--keepParent", symbols, result])
    elif kind == "ipa" or (kind == "pkg" and method in (None, "app-store-connect")):
        if identity:
            raise BuildError("--identity requires --method developer-id", exit_code=2)
        folder = export_archive(path, method=method or "app-store-connect", destination="export",
                                output=output, team=team)
        result = _product(folder, f".{kind}")
    else:
        result = _mac_package(kind, info, output, method or "local", team, identity)
    if not result.is_file():
        raise BuildError(f"missing exported product: {result}")
    print(f"Exported {result}")
    return result


def _mac_package(kind: str, info: dict, output: Path, method: str,
                 team: str | None, identity: str | None) -> Path:
    from . import signing

    if kind not in ("pkg", "dmg") or method not in ("local", "developer-id"):
        raise BuildError(f"unsupported package: {kind} ({method})", exit_code=2)
    signing_team = team or os.environ.get("XCODE_DEVELOPMENT_TEAM") or info["team"]
    if method == "local":
        if identity:
            raise BuildError("--identity requires --method developer-id", exit_code=2)
        print("Local package only. The container is unsigned and the app retains its archive signature.")
        app = Path(info["app"])
    else:
        role = "Installer" if kind == "pkg" else "Application"
        identity = signing.developer_identity(role, team=signing_team, identity=identity)
        folder = export_archive(Path(info["path"]), method=method, destination="export",
                                output=output, team=signing_team)
        app = _product(folder, ".app")
    signing.verify(app, team=signing_team, platform="macos", developer_id=method == "developer-id")
    result = _export_directory(output, kind) / f"ProxyCat.{kind}"
    if kind == "pkg":
        options = ["--sign", identity, "--timestamp"] if identity else []
        run([require("productbuild"), "--component", app, "/Applications", *options, result])
        if identity:
            run([require("pkgutil"), "--check-signature", result])
    else:
        create_dmg(app, result)
        if identity:
            run([require("codesign"), "--sign", identity, "--timestamp", "--identifier",
                 f"{BUNDLE_ID}.dmg", result])
            run([require("codesign"), "--verify", "--strict", result])
    return result


def create_dmg(app: Path, result: Path, *, name: str = "ProxyCat") -> None:
    with tempfile.TemporaryDirectory() as temp:
        stage = Path(temp)
        run([require("ditto"), app, stage / f"{name}.app"])
        (stage / "Applications").symlink_to("/Applications")
        run([require("hdiutil"), "create", "-volname", name, "-format", "UDZO",
             "-srcfolder", stage, "-o", result])


def register(add, commands) -> None:
    group = commands(add("archive", "Create and manage signed Xcode archives"), "action")
    for parser in (
        group("ios", "Archive the iOS device app", archive, platform="ios"),
        group("macos", "Archive the native macOS app", archive, platform="macos"),
        group("all", "Archive both platforms", archive_all),
    ):
        parser.add_argument("--team", help="Apple team ID (default: $XCODE_DEVELOPMENT_TEAM)")
        parser.add_argument("-c", "--configuration", default="Release", help="default: Release")
        parser.add_argument("--output", type=Path, help="archive directory (default: build/archives)")
        parser.add_argument("--derived-data", type=Path, help="Xcode DerivedData directory")
    listing = group("list", "List ProxyCat archives, newest first", list_archives)
    listing.add_argument("--output", type=Path, help="directory to inspect (default: build/archives)")
    clean = group("clean", "Remove managed archives in build/archives only", clean_archives)
    clean.add_argument("--keep", type=int, default=0, help="retain N newest per platform")
    for parser in (listing, clean):
        parser.add_argument("--platform", choices=tuple(PLATFORMS))

    group = commands(add("export", "Export packages and debug symbols"), "format")
    ipa = group("ipa", "Export an iOS IPA", export, kind="ipa")
    ipa.add_argument("--method", choices=_IPA_METHODS, default="app-store-connect")
    pkg = group("pkg", "Export a macOS installer", export, kind="pkg")
    pkg.add_argument("--method", choices=("app-store-connect", "developer-id", "local"),
                     default="app-store-connect", help="default: app-store-connect")
    dmg = group("dmg", "Create a macOS disk image", export, kind="dmg")
    dmg.add_argument("--method", choices=("local", "developer-id"), default="local",
                     help="default: local (unsigned container)")
    symbols = group("symbols", "Zip archive dSYMs", export, kind="symbols")
    symbols.add_argument("--platform", choices=tuple(PLATFORMS))
    for parser in (ipa, pkg, dmg, symbols):
        parser.add_argument("--archive", type=Path, help="input .xcarchive (default: newest matching)")
        parser.add_argument("--output", type=Path, help="export parent (default: build/exports)")
    for parser in (ipa, pkg, dmg):
        parser.add_argument("--team", help="Apple team ID (default: $XCODE_DEVELOPMENT_TEAM or archive)")
    pkg.add_argument("--identity", help="Developer ID Installer certificate name or SHA-1")
    dmg.add_argument("--identity", help="Developer ID Application certificate name or SHA-1")
