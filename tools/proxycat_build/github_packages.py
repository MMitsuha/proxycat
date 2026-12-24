"""Build the two credential-free GitHub downloads independently of App Store exports."""

from __future__ import annotations

import hashlib
import plistlib
import tempfile
from pathlib import Path
from xml.parsers.expat import ExpatError
from zipfile import BadZipFile, ZipFile

from . import distribution, mihomo, versions, xcode
from .config import BUILD_DIR, GEO_DIR, GEO_FILES, UI_DIR, BuildError, absolute_path
from .distribution import BUNDLE_ID
from .process import require, run


def paths(directory: Path, version: str) -> tuple[Path, Path]:
    return (
        directory / f"ProxyCat-{version}-iOS-Unsigned.ipa",
        directory / f"ProxyCat-{version}-macOS-Preview-NoVPN.dmg",
    )


def _check_inputs() -> None:
    resources = [GEO_DIR / name for _, name in GEO_FILES] + [UI_DIR / "index.html"]
    if not {"device", "macos"} <= mihomo.available_slices() or any(
        not path.is_file() or not path.stat().st_size for path in resources
    ):
        raise BuildError("missing release inputs. Run: python3 build.py setup --target release --assets")


def verify_ipa(path: Path, version: str, build: str) -> None:
    """Validate the packaged device app and every embedded extension, not just its suffix."""
    root = "Payload/ProxyCat.app/"
    try:
        with ZipFile(path) as archive:
            if archive.testzip() is not None:
                raise BuildError(f"damaged IPA: {path}")
            names = set(archive.namelist())
            for target in ("", "PcatExtension", "PcatControl", "PcatWidget"):
                base = root + (f"PlugIns/{target}.appex/" if target else "")
                info = plistlib.loads(archive.read(base + "Info.plist"))
                bundle = f"{BUNDLE_ID}.{target}" if target else BUNDLE_ID
                if (info["CFBundleIdentifier"] != bundle or info["DTPlatformName"] != "iphoneos"
                        or info["CFBundleShortVersionString"] != version
                        or str(info["CFBundleVersion"]) != build
                        or not archive.getinfo(base + info["CFBundleExecutable"]).file_size):
                    raise BuildError(f"incorrect bundle, platform or version in {base}")
                if (base + "embedded.mobileprovision" in names
                        or base + "_CodeSignature/CodeResources" in names):
                    raise BuildError(f"unexpected signing data in {base}")
    except (KeyError, OSError, BadZipFile, plistlib.InvalidFileException, ExpatError, ValueError) as error:
        raise BuildError(f"invalid IPA {path}: {error}") from error


def verify_preview(app: Path, version: str, build: str) -> None:
    info = distribution._read_plist(app / "Contents/Info.plist")
    if (info.get("CFBundleIdentifier") != f"{BUNDLE_ID}.Preview"
            or info.get("ProxyCatVPNEnabled") not in ("NO", False)
            or info.get("CFBundleShortVersionString") != version
            or str(info.get("CFBundleVersion")) != build):
        raise BuildError("expected a matching macOS preview with VPN disabled")


def _ipa(path: Path, work: Path, version: str, build: str) -> None:
    archive = work / "ios.xcarchive"
    xcode.archive_unsigned_ios(archive, work / "ios")
    app = Path(distribution.archive_info(archive)["app"])
    payload = work / "Payload"
    payload.mkdir()
    # Move only the app out of this disposable archive. Keep dSYMs outside the ZIP.
    app.rename(payload / "ProxyCat.app")
    run([require("ditto"), "-c", "-k", "--norsrc", "--keepParent", payload, path])
    verify_ipa(path, version, build)


def _dmg(path: Path, work: Path, version: str, build: str) -> None:
    app = xcode.build_macos(configuration="Release", adhoc=True, derived_data=work / "macos")
    verify_preview(app, version, build)
    run([require("codesign"), "--verify", "--deep", "--strict", app])
    distribution.create_dmg(app, path, name="ProxyCat Preview")
    run([require("hdiutil"), "verify", path])


def build(version: str, *, output: Path | None = None) -> list[Path]:
    destination = absolute_path(output or BUILD_DIR / "github" / version)
    if destination.exists() or destination.is_symlink():
        raise BuildError(f"choose a new --output directory. Already exists: {destination}")
    _check_inputs()
    build_number = versions.build_number()
    destination.parent.mkdir(parents=True, exist_ok=True)
    # Publish the directory only after both formats pass their checks.
    with tempfile.TemporaryDirectory(dir=destination.parent, prefix=".packages-") as temporary:
        work = Path(temporary)
        staged = work / "packages"
        staged.mkdir()
        ipa, dmg = paths(staged, version)
        _ipa(ipa, work, version, build_number)
        _dmg(dmg, work, version, build_number)
        staged.rename(destination)
    packages = list(paths(destination, version))
    for package in packages:
        print(f"Packaged {package}")
    return packages


def notes(body: str, packages: list[Path]) -> str:
    intro = (
        "### 下载说明\n\n"
        "- **iOS Unsigned IPA** 未签名，安装前请自行签名。应用和扩展需要匹配的 "
        "App Group、iCloud 和 Network Extension 权限，普通侧载签名可能无法使用 VPN。\n"
        "- **macOS Preview DMG** 仅供界面预览，不支持 VPN。应用使用本地临时签名，"
        "未经 Apple 公证，系统可能阻止打开。\n"
    )
    lines = []
    for path in packages:
        digest = hashlib.sha256()
        with path.open("rb") as file:
            for chunk in iter(lambda: file.read(1024 * 1024), b""):
                digest.update(chunk)
        lines.append(f"{digest.hexdigest()}  {path.name}")
    return intro + "\n" + body + "\n\n### SHA-256\n\n```text\n" + "\n".join(lines) + "\n```"
