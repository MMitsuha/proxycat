"""Paths, defaults, shared helpers, and the build error type."""

from __future__ import annotations

import ctypes
import errno
import hashlib
import os
import plistlib
import re
import shutil
import sys
from pathlib import Path
from xml.parsers.expat import ExpatError

ROOT = Path(__file__).resolve().parents[2]

LIBMEOW_DIR = ROOT / "libmeow"
MEOW_DIR = ROOT / "meow-rs"
FRAMEWORKS_DIR = ROOT / "Frameworks"
XCFRAMEWORK_PATH = FRAMEWORKS_DIR / "MeowCore.xcframework"
XCODEPROJ_PATH = ROOT / "ProxyCat.xcodeproj"
VERSION_FILE = ROOT / "VERSION"
BUNDLED_ASSETS_DIR = ROOT / "BundledAssets"
GEO_DIR = BUNDLED_ASSETS_DIR / "geo"
UI_DIR = BUNDLED_ASSETS_DIR / "ui"
BUILD_DIR = ROOT / "build"

BUNDLE_ID = "io.proxycat.Pcat"
PREVIEW_BUNDLE_ID = f"{BUNDLE_ID}.Preview"
APPLE_PLATFORMS = ("ios", "macos")
TUNNEL_EXTENSION = "PcatExtension"
PLATFORM_TARGETS: dict[str, tuple[str, ...]] = {
    "ios": ("", TUNNEL_EXTENSION, "PcatControl", "PcatWidget"),
    "macos": ("", TUNNEL_EXTENSION),
}


def target_bundle_id(target: str = "") -> str:
    return f"{BUNDLE_ID}.{target}" if target else BUNDLE_ID

DEFAULT_GEO_BASE = (
    "https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/refs/heads/release"
)
# Map upstream filenames to the case-sensitive defaults in meow-config.
GEO_FILES: tuple[tuple[str, str], ...] = (
    ("geosite.dat", "geosite.dat"),
    ("country.mmdb", "Country.mmdb"),
    ("GeoLite2-ASN.mmdb", "ASN.mmdb"),
)
DEFAULT_UI_TARBALL = (
    "https://github.com/MetaCubeX/metacubexd/releases/latest/download/compressed-dist.tgz"
)

DEFAULT_SCHEME = "Pcat"
DEFAULT_CONFIGURATION = "Debug"
DEFAULT_DEVICE_DESTINATION = "generic/platform=iOS"
DEFAULT_SIM_DESTINATION = "generic/platform=iOS Simulator"

TOOL_ENV = {
    "xcodegen": "XCODEGEN",
    "xcodebuild": "XCODEBUILD",
    "cargo": "CARGO",
}


def absolute_path(value: str | Path) -> Path:
    """Expand the user directory without following symlinks."""
    return Path(value).expanduser().absolute()


class BuildError(RuntimeError):
    """A user-actionable build failure."""

    def __init__(self, message: str, *, exit_code: int = 1) -> None:
        super().__init__(message)
        self.exit_code = exit_code


def is_macos_app(app: Path) -> bool:
    return (app / "Contents/Info.plist").is_file()


def parse_plist(raw: bytes | str, source: str | Path, *, label: str = "property list") -> dict:
    try:
        data = plistlib.loads(raw.encode() if isinstance(raw, str) else raw)
    except (ValueError, plistlib.InvalidFileException, ExpatError) as error:
        raise BuildError(f"invalid {label}: {source}") from error
    if not isinstance(data, dict):
        raise BuildError(f"invalid {label}: {source}")
    return data


def read_plist(path: Path) -> dict:
    try:
        return parse_plist(path.read_bytes(), path)
    except OSError as error:
        raise BuildError(f"could not read {path}: {error}") from error


def app_bundle_id(app: Path, *, macos: bool = False) -> str:
    try:
        identifier = read_plist(app / ("Contents/Info.plist" if macos else "Info.plist"))["CFBundleIdentifier"]
    except (BuildError, KeyError, TypeError) as error:
        raise BuildError(f"could not identify {app}: {error}") from error
    if identifier not in ((BUNDLE_ID, PREVIEW_BUNDLE_ID) if macos else (BUNDLE_ID,)):
        raise BuildError(f"unexpected ProxyCat app identifier: {identifier}")
    return identifier


def nonempty_file(path: Path, *, follow_symlinks: bool = True) -> bool:
    try:
        return (follow_symlinks or not path.is_symlink()) and path.is_file() and path.stat().st_size > 0
    except OSError:
        return False


def remove_path(path: Path) -> bool:
    if path.is_symlink() or path.is_file():
        path.unlink()
    elif path.is_dir():
        shutil.rmtree(path)
    else:
        return False
    return True


def replace_bundle(staged: Path, destination: Path) -> None:
    """Publish a validated bundle staged in a disposable directory on the same volume."""
    try:
        staged.rename(destination)
    except OSError as error:
        if error.errno not in (errno.EEXIST, errno.ENOTEMPTY):
            raise
        if sys.platform == "darwin":
            # RENAME_SWAP leaves the previous bundle in the staging directory.
            rename_swap = 0x00000002  # Darwin sys/stdio.h
            renamex_np = ctypes.CDLL(None, use_errno=True).renamex_np
            renamex_np.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
            if renamex_np(os.fsencode(staged), os.fsencode(destination), rename_swap) != 0:
                raise OSError(os.strerror(ctypes.get_errno()))
        else:
            previous = staged.parent / "previous"
            destination.rename(previous)
            try:
                staged.rename(destination)
            except BaseException:
                previous.rename(destination)
                raise


def sha256_file(path: Path) -> bytes:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        while chunk := handle.read(1024 * 1024):
            digest.update(chunk)
    return digest.digest()


def human_size(size: int) -> str:
    value = float(size)
    for unit in ("B", "KiB", "MiB", "GiB", "TiB"):
        if value < 1024 or unit == "TiB":
            return f"{int(value)} B" if unit == "B" else f"{value:.1f} {unit}"
        value /= 1024
    return f"{size} B"


def resolve_team(team: str | None = None, *, fallback: str | None = None) -> str | None:
    return (team or os.environ.get("XCODE_DEVELOPMENT_TEAM") or fallback or "").strip() or None


def resolve_configuration(value: str | None = None) -> str:
    return value or os.environ.get("CONFIGURATION") or DEFAULT_CONFIGURATION


def validate_version_number(value: str, label: str = "version or build number") -> str:
    if not re.fullmatch(r"[0-9]+(?:\.[0-9]+){0,2}", value):
        raise BuildError(f"invalid {label}: {value!r}", exit_code=2)
    return value


def asc_credentials(*, required: bool = False) -> tuple[str, str, Path] | None:
    keys = ("ASC_KEY_ID", "ASC_ISSUER_ID", "ASC_KEY_PATH")
    key, issuer, filename = (os.environ.get(name, "").strip() for name in keys)
    if not any((key, issuer, filename)):
        if not required:
            return None
        raise BuildError("set ASC_KEY_ID, ASC_ISSUER_ID and ASC_KEY_PATH for a team API key", exit_code=2)
    if not all((key, issuer, filename)):
        raise BuildError(f"set {', '.join(keys)} together", exit_code=2)
    path = absolute_path(filename)
    if not path.is_file():
        raise BuildError("ASC_KEY_PATH must point to a readable .p8 file", exit_code=2)
    return key, issuer, path


def add_team(*parsers, help: str = "Apple team ID (default: $XCODE_DEVELOPMENT_TEAM)") -> None:
    for parser in parsers:
        parser.add_argument("--team", help=help)


def add_derived_data(*parsers) -> None:
    for parser in parsers:
        parser.add_argument("--derived-data", type=absolute_path, help="Xcode DerivedData directory")


def add_platform(*parsers, positional: bool = False, default: str | None = None) -> None:
    flag = "platform" if positional else "--platform"
    kwargs = {"choices": APPLE_PLATFORMS, **({} if default is None else {"default": default})}
    for parser in parsers:
        parser.add_argument(flag, **kwargs)


def add_configuration(*parsers, **kwargs) -> None:
    for parser in parsers:
        parser.add_argument("-c", "--configuration", **kwargs)
