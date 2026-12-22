"""Signing command tests using only synthetic identities, profiles and tool output."""

import argparse
import io
import json
import os
import plistlib
import subprocess
import tempfile
import unittest
from contextlib import ExitStack, redirect_stdout
from datetime import datetime
from pathlib import Path
from unittest.mock import patch

from tools.proxycat_build import cli, signing
from tools.proxycat_build.config import BuildError
from tools.tests.test_distribution import make_archive


def rights(target="", platform="ios"):
    identifier = "TEAM.io.proxycat.Pcat" + ("." + target if target else "")
    result = {"com.apple.developer.team-identifier": "TEAM",
              "com.apple.security.application-groups": ["group.io.proxycat"]}
    if platform == "macos":
        result["com.apple.application-identifier"] = identifier
        for key in ("app-sandbox", "network.client", "network.server"):
            result["com.apple.security." + key] = True
    else:
        result["application-identifier"] = identifier
    if target in ("", "PcatExtension"):
        result["com.apple.developer.networking.networkextension"] = ["packet-tunnel-provider"]
    if not target:
        result.update({
            "com.apple.developer.icloud-container-identifiers": ["iCloud.io.proxycat.Pcat"],
            "com.apple.developer.ubiquity-container-identifiers": ["iCloud.io.proxycat.Pcat"],
            "com.apple.developer.icloud-services": ["CloudDocuments"],
        })
    return result


def profile(target="", platform="ios", *, expires=2099):
    return {"Name": "ProxyCat " + target, "TeamIdentifier": ["TEAM"],
            "Platform": ["iOS" if platform == "ios" else "OSX"],
            "ExpirationDate": datetime(expires, 1, 1), "Entitlements": rights(target, platform),
            "ProvisionedDevices": ["sensitive-udid"], "DeveloperCertificates": [b"private-data"]}


class SigningTests(unittest.TestCase):
    def setUp(self):
        stack = ExitStack()
        self.addCleanup(stack.close)
        self.root = Path(stack.enter_context(tempfile.TemporaryDirectory()))
        self.logs = stack.enter_context(redirect_stdout(io.StringIO()))
        stack.enter_context(patch.dict(os.environ, {"XCODE_DEVELOPMENT_TEAM": "TEAM"}, clear=True))
        stack.enter_context(patch.object(Path, "home", return_value=self.root))
        stack.enter_context(patch.object(signing, "require", side_effect=lambda name: name))
        self.run = stack.enter_context(patch.object(signing, "run", side_effect=self.fake_tool))
        stack.enter_context(patch("subprocess.run", side_effect=AssertionError("unexpected tool")))
        self.parser = argparse.ArgumentParser()
        signing.register(cli._commands(self.parser), cli._commands)
        self.digests = ["A" * 40, "B" * 40, "C" * 40]
        self.overrides = {}
        self.hardened = True
        self.notary_status = "Accepted"

    def invoke(self, *args):
        values = vars(self.parser.parse_args(args))
        values.pop("command")
        return values.pop("handler")(**values)

    def fake_tool(self, args, **kwargs):
        output = errors = ""
        if args[:2] == ["security", "find-identity"]:
            if args[-1] == "basic":
                output = f'1) {self.digests[2]} "Developer ID Installer: Example (TEAM)"\n'
            else:
                output = (f'1) {self.digests[0]} "Apple Distribution: Example (TEAM)"\n'
                          f'2) {self.digests[1]} "Developer ID Application: Example (TEAM)"\n'
                          f'3) {"F" * 40} "Apple Distribution: Example (OTHER)"\n')
        elif args[:2] == ["security", "cms"]:
            output = args[-1].read_text()
        elif args[:2] == ["codesign", "--display"]:
            bundle = args[-1]
            target = bundle.stem if bundle.suffix == ".appex" else ""
            platform = "macos" if (bundle / "Contents").exists() else "ios"
            entitlements = rights(target, platform)
            entitlements.update(self.overrides.get(target, {}))
            output = plistlib.dumps(entitlements).decode()
            identifier = "io.proxycat.Pcat" + ("." + target if target else "")
            flags = "0x10000(runtime)" if self.hardened else "0x0(none)"
            errors = (f"Identifier={identifier}\nTeamIdentifier=TEAM\n"
                      f"CodeDirectory v=20500 size=10 flags={flags} hashes=5\n"
                      "Authority=Developer ID Application: Example (TEAM)\n")
        elif args[:3] == ["xcrun", "notarytool", "submit"]:
            self.assertTrue(args[3].is_file())
            output = json.dumps({"status": self.notary_status, "id": "submission-id",
                                 "message": "sensitive-data"})
        elif args[0] == "ditto":
            args[-1].touch()
        return subprocess.CompletedProcess(args, 0, output, errors)

    def app(self, platform="ios"):
        archive = make_archive(self.root / f"{platform}.xcarchive", platform)
        app = archive / "Products/Applications/ProxyCat.app"
        plugins = app / ("Contents/PlugIns" if platform == "macos" else "PlugIns")
        targets = ["PcatExtension"] if platform == "macos" else [
            "PcatExtension", "PcatControl", "PcatWidget"
        ]
        for target in targets:
            base = plugins / f"{target}.appex"
            if platform == "macos":
                base /= "Contents"
            base.mkdir(parents=True)
            (base / "Info.plist").write_bytes(plistlib.dumps({
                "CFBundleIdentifier": f"io.proxycat.Pcat.{target}"
            }))
        return app

    def write_profile(self, data, *, legacy=False):
        folder = self.root / "Library" / ("MobileDevice" if legacy else "Developer/Xcode/UserData")
        folder /= "Provisioning Profiles"
        folder.mkdir(exist_ok=True, parents=True)
        suffix = ".mobileprovision" if data["Platform"] == ["iOS"] else ".provisionprofile"
        (folder / (data["Name"] + suffix)).write_bytes(plistlib.dumps(data))

    def test_identity_policy_and_team_match_for_developer_id(self):
        results = self.invoke("sign", "identities", "--team", "TEAM")
        self.assertEqual([item["sha1"] for item in results], self.digests)
        self.assertEqual(signing.developer_identity("Application", team="TEAM", identity=None),
                         self.digests[1])
        self.assertEqual(signing.developer_identity("Installer", team="TEAM", identity=self.digests[2]),
                         "Developer ID Installer: Example (TEAM)")
        with self.assertRaisesRegex(BuildError, "Installer"):
            signing.developer_identity("Installer", team="TEAM", identity=self.digests[1])
        with self.assertRaisesRegex(BuildError, "Application"):
            signing.developer_identity("Application", team="OTHER", identity=None)

    def test_development_identity_uses_certificate_team_instead_of_personal_id(self):
        result = subprocess.CompletedProcess([], 0,
            f'1) {self.digests[0]} "Apple Development: Example (PERSONAL)"', "")
        with patch.object(signing, "_probe", return_value=result), patch.object(
            signing, "_development_teams", return_value={self.digests[0]: "TEAM"}
        ):
            self.assertEqual(signing.identities(team="TEAM")[0]["team"], "TEAM")
            self.assertEqual(signing.identities(team="PERSONAL"), [])

    def test_profile_listing_filters_both_locations_and_excludes_device_and_certificate_data(self):
        self.write_profile(profile("PcatControl", expires=2000))
        self.write_profile(profile("PcatExtension", "macos"), legacy=True)
        results = self.invoke("sign", "profiles", "--team", "TEAM")
        self.assertEqual(len(results), 2)
        self.assertTrue(results[0]["expired"])
        self.assertEqual(results[1]["platforms"], ["macos"])
        self.assertEqual(signing.profiles(platform="macos"), results[1:])
        for value in ("sensitive-udid", "private-data", "entitlements"):
            self.assertNotIn(value, json.dumps(results) + self.logs.getvalue())

    def test_strict_doctor_checks_every_target_and_profile_capability(self):
        for target in ("", "PcatExtension", "PcatControl", "PcatWidget"):
            self.write_profile(profile(target))
        for target in ("", "PcatExtension"):
            self.write_profile(profile(target, "macos"))
        self.assertEqual(self.invoke("sign", "doctor", "--strict")["missing_profiles"], [])
        incomplete = profile("PcatExtension")
        incomplete["Entitlements"].pop("com.apple.developer.networking.networkextension")
        self.write_profile(incomplete)
        self.write_profile(profile("PcatWidget", expires=2000))
        report = signing.doctor(platform="ios")
        self.assertEqual(report["missing_profiles"],
                         ["ios io.proxycat.Pcat.PcatExtension", "ios io.proxycat.Pcat.PcatWidget"])
        with self.assertRaisesRegex(BuildError, "PcatExtension.*PcatWidget"):
            signing.doctor(strict=True)
        with self.assertRaisesRegex(BuildError, "identity"):
            signing.doctor(team="NOIDENTITY")

    def test_verify_archive_validates_all_ios_targets_including_widget(self):
        app = self.app()
        report = self.invoke("sign", "verify", "--archive", str(app.parents[2]))
        self.assertEqual(report["team"], "TEAM")
        self.assertEqual(report["platform"], "ios")
        self.assertEqual(len(report["verified"]), 4)
        self.assertIn("--deep", self.run.call_args_list[0].args[0])
        self.assertIn("--strict", self.run.call_args_list[0].args[0])
        widget = app / "PlugIns/PcatWidget.appex"
        widget.rename(widget.with_suffix(".missing"))
        with self.assertRaisesRegex(BuildError, "PcatWidget"):
            signing.verify(app)

    def test_only_profile_permissions_may_use_wildcards(self):
        app = self.app()
        data = profile()
        data["Entitlements"]["com.apple.developer.icloud-services"] = "*"
        data["Entitlements"]["com.apple.developer.icloud-container-identifiers"] = ["iCloud.*"]
        (app / "embedded.mobileprovision").write_bytes(plistlib.dumps(data))
        self.assertEqual(signing.verify(app)["team"], "TEAM")
        self.overrides = {"": {"com.apple.developer.icloud-services": ["*"]}}
        with self.assertRaisesRegex(BuildError, "icloud-services"):
            signing.verify(app)

    def test_verify_rejects_entitlement_team_and_embedded_profile_mismatches(self):
        app = self.app()
        for target, key, value in (
            ("PcatExtension", "com.apple.developer.networking.networkextension", []),
            ("PcatWidget", "com.apple.security.application-groups", ["wrong.group"]),
            ("PcatControl", "com.apple.developer.team-identifier", "OTHER"),
            ("PcatControl", "application-identifier", "TEAM.io.proxycat.Pcat"),
            ("", "com.apple.developer.icloud-services", []),
        ):
            self.overrides = {target: {key: value}}
            with self.subTest(key=key), self.assertRaisesRegex(BuildError, target or "ProxyCat"):
                signing.verify(app)
        self.overrides = {}
        (app / "embedded.mobileprovision").write_bytes(plistlib.dumps(profile(expires=2000)))
        with self.assertRaisesRegex(BuildError, "expired"):
            signing.verify(app)

    def test_developer_id_requires_mac_and_hardened_runtime(self):
        app = self.app("macos")
        self.assertEqual(len(signing.verify(app, developer_id=True)["verified"]), 2)
        with self.assertRaisesRegex(BuildError, "ios"):
            signing.verify(app, platform="ios")
        self.hardened = False
        with self.assertRaisesRegex(BuildError, "hardened runtime"):
            signing.verify(app, developer_id=True)

    def test_notarize_app_submits_temporary_zip_and_requires_accepted_status(self):
        app = self.app("macos")
        with self.assertRaisesRegex(BuildError, "keychain-profile"):
            signing.notarize(app)
        self.run.assert_not_called()
        result = self.invoke("sign", "notarize", str(app), "--keychain-profile", "local-profile")
        self.assertEqual(result["status"], "Accepted")
        submit = self.run.call_args
        self.assertIn("--wait", submit.args[0])
        self.assertIn("local-profile", submit.args[0])
        self.assertTrue(submit.kwargs["quiet"])
        self.assertFalse(submit.args[0][3].exists())
        self.assertTrue(app.is_dir())
        self.notary_status = "Invalid"
        with (
            patch.dict(os.environ, {"NOTARY_KEYCHAIN_PROFILE": "local-profile"}),
            self.assertRaisesRegex(BuildError, "Invalid.*submission-id") as caught,
        ):
            signing.notarize(app)
        for value in ("sensitive-data", "local-profile"):
            self.assertNotIn(value, self.logs.getvalue() + str(caught.exception))

    def test_staple_validates_ticket_and_rejects_zip(self):
        path = self.root / "test.pkg"
        path.touch()
        self.assertEqual(self.invoke("sign", "staple", str(path)), path)
        self.assertEqual([c.args[0] for c in self.run.call_args_list],
                         [["xcrun", "stapler", action, path] for action in ("staple", "validate")])
        archive = self.root / "test.zip"
        archive.touch()
        with self.assertRaisesRegex(BuildError, "macOS"):
            signing.staple(archive)
