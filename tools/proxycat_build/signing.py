"""Inspect local signing prerequisites and verify ProxyCat's nested signatures."""

from __future__ import annotations

import hashlib
import json
import os
import plistlib
import re
import ssl
import tempfile
from datetime import datetime, timezone
from pathlib import Path
from xml.parsers.expat import ExpatError

from . import distribution
from .config import BuildError
from .distribution import BUNDLE_ID, PLATFORMS
from .process import require, run

_GROUPS = "com.apple.security.application-groups"
_NETWORK = "com.apple.developer.networking.networkextension"
_CLOUD = "com.apple.developer.icloud-container-identifiers"
_CLOUD_SERVICE = "com.apple.developer.icloud-services"
_UBIQUITY = "com.apple.developer.ubiquity-container-identifiers"
_TEAM = "com.apple.developer.team-identifier"
_TUNNEL = "PcatExtension"
_TARGETS = {"ios": ("", _TUNNEL, "PcatControl", "PcatWidget"), "macos": ("", _TUNNEL)}
_DEVELOPMENT = ("Apple Development:", "iPhone Developer:", "Mac Developer:")
_DISTRIBUTION = ("Apple Distribution:", "iPhone Distribution:",
                 "3rd Party Mac Developer Application:", "Mac App Distribution:")
_INSTALLERS = ("Developer ID Installer:", "3rd Party Mac Developer Installer:",
               "Mac Installer Distribution:")


def _probe(command: list, operation: str):
    # Do not echo raw profiles, device lists or keychain query output on failure.
    result = run(command, capture=True, quiet=True, check=False)
    if result.returncode:
        raise BuildError(f"{operation} failed (exit {result.returncode})")
    return result


def _development_teams(security: str, prefix: str) -> dict[str, str]:
    # Apple Development common names end in a personal identifier. Team IDs are
    # in the public certificate's organizational unit. Match by keychain fingerprint.
    pem = _probe([security, "find-certificate", "-a", "-c", prefix, "-p"],
                 "reading development certificate subjects").stdout
    teams = {}
    with tempfile.TemporaryDirectory() as tmp:
        public = Path(tmp) / "certificate.pem"
        for cert in re.findall(r"-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----",
                               pem, re.DOTALL):
            public.write_text(cert + "\n", encoding="ascii")
            subject = _probe([require("openssl"), "x509", "-in", public, "-noout",
                              "-subject", "-nameopt", "RFC2253"], "reading certificate team").stdout
            match = re.search(r"\bOU=([A-Z0-9]+)\b", subject)
            if match:
                fingerprint = hashlib.sha1(ssl.PEM_cert_to_DER_cert(cert)).hexdigest().upper()
                teams[fingerprint] = match.group(1)
    return teams


def _identities(team: str | None) -> list[dict]:
    security = require("security")
    found = []
    subjects = {}
    for policy in ("codesigning", "basic"):
        text = _probe([security, "find-identity", "-v", "-p", policy],
                      "listing signing identities").stdout
        for digest, name in re.findall(r'\d+\)\s+([A-Fa-f0-9]{40})\s+"(.+)"', text):
            if policy == "basic" and not name.startswith(_INSTALLERS):
                continue
            if policy == "codesigning" and not name.startswith(
                (*_DEVELOPMENT, *_DISTRIBUTION, "Developer ID Application:")
            ):
                continue
            digest = digest.upper()
            if name.startswith(_DEVELOPMENT):
                prefix = name.split(":", 1)[0]
                if prefix not in subjects:
                    subjects[prefix] = _development_teams(security, prefix)
                owner = subjects[prefix].get(digest)
            else:
                match = re.search(r"\(([A-Z0-9]+)\)$", name)
                owner = match.group(1) if match else None
            if team is None or owner == team:
                found.append({"name": name, "sha1": digest, "team": owner})
    return found


def identities(*, team: str | None = None) -> list[dict]:
    items = _identities(team)
    for item in items:
        print(f"{item['sha1']}  {item['team'] or '?'}  {item['name']}")
    if not items:
        print("No matching valid Apple signing identities.")
    return items


def developer_identity(role: str, *, team: str | None, identity: str | None) -> str:
    label = f"Developer ID {role}"
    matches = [item for item in _identities(team) if item["name"].startswith(label + ":")
               and (not identity or item["name"] == identity or item["sha1"] == identity.upper())]
    if len(matches) != 1:
        raise BuildError(f"expected one valid {label} identity, found {len(matches)}. "
                         "Check 'sign identities' and specify --team or --identity.")
    # productbuild expects the common name. codesign accepts an unambiguous digest.
    return matches[0]["name" if role == "Installer" else "sha1"]


def _plist(text: str, source: Path) -> dict:
    try:
        data = plistlib.loads(text.encode())
        if isinstance(data, dict):
            return data
    except (plistlib.InvalidFileException, ValueError, ExpatError):
        pass
    raise BuildError(f"invalid or missing signing data: {source.name}")


def _strings(value) -> list[str]:
    return [v for v in value if isinstance(v, str)] if isinstance(value, list) else []


def _profile(path: Path) -> dict:
    text = _probe([require("security"), "cms", "-D", "-i", path],
                  f"decoding {path.name}").stdout
    data = _plist(text, path)
    entitlements = data.get("Entitlements")
    expires = data.get("ExpirationDate")
    if not isinstance(entitlements, dict) or not isinstance(expires, datetime):
        raise BuildError(f"invalid provisioning profile: {path.name}")
    expires = expires.replace(tzinfo=timezone.utc)
    account = entitlements.get("application-identifier") or entitlements.get(
        "com.apple.application-identifier", "")
    platforms = {"ios": "ios", "osx": "macos", "macos": "macos"}
    return {
        "name": str(data.get("Name", path.stem)),
        "teams": _strings(data.get("TeamIdentifier")),
        "platforms": [platforms[p.lower()] for p in _strings(data.get("Platform"))
                      if p.lower() in platforms],
        "bundle_id": str(account).partition(".")[2],
        "expires": expires.date().isoformat(), "expired": expires <= datetime.now(timezone.utc),
        "entitlements": entitlements,
    }


def _local_profiles(team: str | None, platform: str | None) -> list[dict]:
    library = Path.home() / "Library"
    folders = (library / "Developer/Xcode/UserData/Provisioning Profiles",
               library / "MobileDevice/Provisioning Profiles")
    items = []
    for folder in folders:
        for path in sorted(folder.glob("*")):
            if path.suffix not in (".mobileprovision", ".provisionprofile") or not path.is_file():
                continue
            try:
                item = _profile(path)
            except BuildError as error:
                print(f"Skipped {path.name}: {error}")
                continue
            if ((not team or team in item["teams"])
                    and (not platform or platform in item["platforms"])):
                items.append(item)
    return items


def profiles(*, team: str | None = None, platform: str | None = None) -> list[dict]:
    require("security")
    items = _local_profiles(team, platform)
    for item in items:
        item.pop("entitlements")
        state = "expired" if item["expired"] else "expires"
        print(f"{','.join(item['platforms'])}  {','.join(item['teams'])}  {item['bundle_id']}  "
              f"{state} {item['expires']}  {item['name']}")
    if not items:
        print("No matching provisioning profiles.")
    return items


def _bundle(target: str) -> str:
    return f"{BUNDLE_ID}.{target}" if target else BUNDLE_ID


def _missing(rights: dict, target: str, platform: str, *, profile: bool) -> list[str]:
    expected = {_GROUPS: "group.io.proxycat"}
    if target in ("", _TUNNEL):
        expected[_NETWORK] = "packet-tunnel-provider"
    if not target:
        expected.update({_CLOUD: f"iCloud.{BUNDLE_ID}", _UBIQUITY: f"iCloud.{BUNDLE_ID}",
                         _CLOUD_SERVICE: "CloudDocuments"})
    missing = []
    for key, value in expected.items():
        entry = rights.get(key)
        allowed = [entry] if profile and isinstance(entry, str) else _strings(entry)
        wildcard = profile and any(v.endswith("*") and value.startswith(v[:-1]) for v in allowed)
        if value not in allowed and not wildcard:
            missing.append(key)
    if platform == "macos" and not profile:
        for name in ("app-sandbox", "network.client", "network.server"):
            key = f"com.apple.security.{name}"
            if rights.get(key) is not True:
                missing.append(key)
    return missing


def _covers(item: dict, platform: str, target: str, team: str) -> bool:
    return (not item["expired"] and team in item["teams"] and platform in item["platforms"]
            and item["entitlements"].get(_TEAM, team) == team
            and item["bundle_id"] == _bundle(target)
            and not _missing(item["entitlements"], target, platform, profile=True))


def doctor(*, team: str | None = None, platform: str | None = None, strict: bool = False) -> dict:
    team = team or os.environ.get("XCODE_DEVELOPMENT_TEAM")
    if not team:
        raise BuildError("sign doctor requires --team or XCODE_DEVELOPMENT_TEAM", exit_code=2)
    for tool in ("xcodebuild", "codesign", "security"):
        require(tool)
    items = _identities(team)
    profiles = _local_profiles(team, platform)
    available = [item["name"].split(":", 1)[0] for item in items]
    missing = []
    print(f"Team {team} signing identities: {', '.join(available) or 'none'}")
    for system in ([platform] if platform else PLATFORMS):
        for target in _TARGETS[system]:
            label = f"{system} {_bundle(target)}"
            valid = any(_covers(p, system, target, team) for p in profiles)
            if not valid:
                missing.append(label)
            print(f"{label}  {'OK' if valid else 'missing valid profile with required capabilities'}")
    if not any(item["name"].startswith((*_DEVELOPMENT, *_DISTRIBUTION)) for item in items):
        raise BuildError("no valid Apple development or distribution identity for this team")
    if missing:
        if strict:
            raise BuildError("missing valid provisioning profiles: " + ", ".join(missing))
        print("Xcode automatic signing may obtain missing profiles. Use --strict to require local copies.")
    return {"team": team, "identities": available, "missing_profiles": missing}


def _verify_bundle(
    bundle: Path, target: str, platform: str, team: str | None, developer_id: bool,
) -> str:
    if not bundle.is_dir() or bundle.is_symlink():
        raise BuildError(f"missing or invalid signed bundle: {bundle}")
    result = _probe([require("codesign"), "--display", "--verbose=4", "--xml",
                     "--entitlements", "-", bundle], f"reading signature for {bundle.name}")
    fields = dict(line.split("=", 1) for line in result.stderr.splitlines() if "=" in line)
    actual = fields.get("TeamIdentifier")
    if not actual or actual == "not set" or (team and actual != team):
        raise BuildError(f"missing or mismatched signing team: {bundle.name}")
    if fields.get("Identifier") != _bundle(target):
        raise BuildError(f"unexpected signing identifier for {bundle.name}, expected {_bundle(target)}")
    rights = _plist(result.stdout, bundle)
    if rights.get(_TEAM) != actual:
        raise BuildError(f"team entitlement does not match signature: {bundle.name}")
    app_id = rights.get("application-identifier") or rights.get("com.apple.application-identifier")
    if not app_id or str(app_id).partition(".")[2] != _bundle(target):
        raise BuildError(f"incorrect application identifier: {bundle.name}")
    missing = _missing(rights, target, platform, profile=False)
    if missing:
        raise BuildError(f"{bundle.name} missing required entitlements: {', '.join(missing)}")
    if developer_id and ("Authority=Developer ID Application:" not in result.stderr
                         or "runtime" not in fields.get("CodeDirectory v", "")
                         or rights.get("com.apple.security.get-task-allow")
                         or rights.get("get-task-allow")):
        raise BuildError(f"{bundle.name} requires Developer ID Application and hardened runtime "
                         "without debug entitlements")
    profile = bundle / ("Contents/embedded.provisionprofile" if platform == "macos"
                        else "embedded.mobileprovision")
    if profile.exists() and not _covers(_profile(profile), platform, target, actual):
        raise BuildError(f"expired or incompatible embedded provisioning profile: {bundle.name}")
    print(f"Verified {_bundle(target)} ({actual})")
    return actual


def verify(
    path: Path | None = None, *, archive: Path | None = None, platform: str | None = None,
    team: str | None = None, developer_id: bool = False,
) -> dict:
    if path and archive:
        raise BuildError("pass a path or --archive, not both", exit_code=2)
    if developer_id and platform == "ios":
        raise BuildError("Developer ID requires macOS", exit_code=2)
    platform = "macos" if developer_id else platform
    source = Path(path or archive or distribution.latest_archive(platform)).expanduser().absolute()
    team = team or os.environ.get("XCODE_DEVELOPMENT_TEAM")
    if archive or source.suffix == ".xcarchive":
        info = distribution.archive_info(source)
        if info["bundle_id"] != BUNDLE_ID or (team and info["team"] and team != info["team"]):
            raise BuildError(f"unexpected bundle identifier or team in {source}")
        team = team or info["team"]
        app = Path(info["app"])
    else:
        app = source
    if app.suffix != ".app" or not app.is_dir():
        raise BuildError(f"expected an .app or .xcarchive: {source}")
    system = "macos" if (app / "Contents/Info.plist").is_file() else "ios"
    if platform and system != platform:
        raise BuildError(f"expected {platform}, got {system}: {source}")
    plugins = app / ("Contents/PlugIns" if system == "macos" else "PlugIns")
    run([require("codesign"), "--verify", "--deep", "--strict", "--verbose=2", app])
    for target in _TARGETS[system]:
        bundle = plugins / f"{target}.appex" if target else app
        team = _verify_bundle(bundle, target, system, team, developer_id)
    return {"app": str(app), "platform": system, "team": team,
            "verified": [_bundle(target) for target in _TARGETS[system]]}


def _notary_path(path: Path, *, allow_zip: bool = False) -> Path:
    path = Path(path).expanduser().absolute()
    if path.suffix == ".app" and (path / "Contents/Info.plist").is_file():
        return path
    formats = (".dmg", ".pkg", ".zip") if allow_zip else (".dmg", ".pkg")
    if path.suffix in formats and path.is_file():
        return path
    raise BuildError(f"expected a macOS .app or {', '.join(formats)}: {path}", exit_code=2)


def notarize(path: Path, *, keychain_profile: str | None = None) -> dict:
    path = _notary_path(path, allow_zip=True)
    profile = keychain_profile or os.environ.get("NOTARY_KEYCHAIN_PROFILE")
    if not profile:
        raise BuildError("set --keychain-profile or NOTARY_KEYCHAIN_PROFILE "
                         "(xcrun notarytool store-credentials)", exit_code=2)
    with tempfile.TemporaryDirectory() as tmp:
        upload = path
        if path.suffix == ".app":
            verify(path, developer_id=True)
            upload = Path(tmp) / f"{path.stem}.zip"
            run([require("ditto"), "-c", "-k", "--keepParent", path, upload])
        print(f"Submitting {path.name} for notarization and waiting for Apple", flush=True)
        response = run([require("xcrun"), "notarytool", "submit", upload, "--keychain-profile",
                        profile, "--wait", "--output-format", "json"],
                       capture=True, quiet=True, check=False)
    try:
        data = json.loads(response.stdout)
    except (ValueError, TypeError):
        data = {}
    if not isinstance(data, dict):
        data = {}
    submission = str(data.get("id") or "unknown")
    status = data.get("status")
    if response.returncode or status != "Accepted":
        raise BuildError(f"notarization failed ({status or 'no response'}, id {submission}). "
                         "Check the keychain profile and inspect 'xcrun notarytool log'.")
    print(f"Notarization accepted: {submission}")
    return {"path": str(path), "status": status, "id": submission}


def staple(path: Path) -> Path:
    path = _notary_path(path)
    xcrun = require("xcrun")
    run([xcrun, "stapler", "staple", path])
    run([xcrun, "stapler", "validate", path])
    print(f"Stapled and validated {path}")
    return path


def register(add, commands) -> None:
    group = commands(add("sign", "Check code signing and notarize macOS packages"), "action")
    check = group("doctor", "Check signing identities and target provisioning", doctor)
    check.add_argument("--strict", action="store_true", help="require matching local profiles")
    names = group("identities", "List valid Apple signing identities", identities)
    installed = group("profiles", "List local provisioning profiles and expiration dates", profiles)
    validate = group("verify", "Verify signatures, team and entitlements for the app and extensions",
                     verify)
    validate.add_argument("path", nargs="?", type=Path, help=".app or .xcarchive (default: latest)")
    validate.add_argument("--archive", type=Path, help="explicit .xcarchive path")
    validate.add_argument("--developer-id", action="store_true",
                          help="require Developer ID and hardened runtime for macOS")
    for parser in (check, names, installed, validate):
        parser.add_argument("--team", help="Apple team ID")
    for parser in (check, installed, validate):
        parser.add_argument("--platform", choices=tuple(PLATFORMS))
    submit = group("notarize", "Submit a macOS package to Apple and wait for the result", notarize)
    submit.add_argument("path", type=Path, help="macOS .app, .pkg, .dmg or .zip")
    submit.add_argument("--keychain-profile", help="stored credentials (default: $NOTARY_KEYCHAIN_PROFILE)")
    attach = group("staple", "Attach and validate a notarization ticket", staple)
    attach.add_argument("path", type=Path, help="macOS .app, .pkg or .dmg")
