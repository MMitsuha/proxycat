"""Exercise archive/export commands in temporary directories without invoking Xcode."""

import argparse
import io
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
from tools.proxycat_build import distribution as dist
from tools.proxycat_build.config import BuildError


def make_archive(path, platform="ios", *, version="1.2.3", build="42", bundle=dist.BUNDLE_ID):
    app = path / "Products/Applications/ProxyCat.app"
    info = {"CFBundleIdentifier": bundle, "CFBundleShortVersionString": version,
            "CFBundleVersion": build}
    properties = dict(info, ApplicationPath="Applications/ProxyCat.app", Team="TEAM")
    base = app if platform == "ios" else app / "Contents"
    base.mkdir(parents=True)
    info["DTPlatformName"] = "iphoneos" if platform == "ios" else "macosx"
    (base / "Info.plist").write_bytes(plistlib.dumps(info, fmt=plistlib.FMT_BINARY))
    (path / "Info.plist").write_bytes(plistlib.dumps({"ApplicationProperties": properties}))
    return path


class DistributionTests(unittest.TestCase):
    def setUp(self):
        stack = ExitStack()
        self.addCleanup(stack.close)
        self.root = Path(stack.enter_context(tempfile.TemporaryDirectory()))
        self.logs = stack.enter_context(redirect_stdout(io.StringIO()))
        stack.enter_context(patch.dict(os.environ, {
            "PROXYCAT_MARKETING_VERSION": "1.2.3", "PROXYCAT_BUILD_NUMBER": "42",
            "XCODE_DEVELOPMENT_TEAM": "TEAM",
        }, clear=True))
        stack.enter_context(patch.object(dist, "BUILD_DIR", self.root))
        stack.enter_context(patch.object(dist, "require", side_effect=lambda name: name))
        self.generate = stack.enter_context(patch.object(dist.project, "generate"))
        self.slices = stack.enter_context(patch.object(dist.mihomo, "available_slices",
                                                       return_value={"device", "macos"}))
        self.initialize = stack.enter_context(patch.object(dist.mihomo, "initialize"))
        self.build = stack.enter_context(patch.object(dist.mihomo, "build"))
        self.run = stack.enter_context(patch.object(dist, "run", side_effect=self.fake_tool))
        stack.enter_context(patch("subprocess.run", side_effect=AssertionError("unexpected tool")))
        self.plists = []
        self.parser = argparse.ArgumentParser()
        dist.register(cli._commands(self.parser), cli._commands)

    def invoke(self, *args):
        values = vars(self.parser.parse_args(args))
        values.pop("command")
        return values.pop("handler")(**values)

    def fake_tool(self, args, **kwargs):
        if args[0] == "xcodebuild":
            path = args[args.index("-archivePath") + 1]
            if "-exportArchive" in args:
                folder = args[args.index("-exportPath") + 1]
                self.assertEqual(list(folder.iterdir()), [])
                plist = args[args.index("-exportOptionsPlist") + 1]
                options = plistlib.loads(plist.read_bytes())
                self.plists.append(options)
                if options["method"] == "developer-id":
                    (folder / "ProxyCat.app").mkdir()
                elif options["method"] != "validation" and options["destination"] == "export":
                    ext = "ipa" if dist.archive_info(path)["platform"] == "ios" else "pkg"
                    (folder / f"ProxyCat.{ext}").touch()
            else:
                mac = dist.PLATFORMS["macos"] in args
                make_archive(path, "macos" if mac else "ios")
        elif args[0] in ("hdiutil", "productbuild", "ditto"):
            args[-1].touch()
        return subprocess.CompletedProcess(args, 0, "", "")

    def test_archive_all_uses_device_and_native_destinations_and_pins_versions(self):
        output = self.root / "archive output"
        paths = self.invoke("archive", "all", "--output", str(output), "--team", "TEAM")
        self.assertEqual(self.generate.call_count, 2)
        self.build.assert_not_called()
        for platform, path, call in zip(("ios", "macos"), paths, self.run.call_args_list):
            self.assertEqual(path.parent, output)
            self.assertEqual(dist.latest_archive(platform, output=output), path)
            self.assertEqual(dist.archive_info(path)["platform"], platform)
            command = call.args[0]
            self.assertIn(dist.PLATFORMS[platform], command)
            for argument in ("Release", "-allowProvisioningUpdates", "MARKETING_VERSION=1.2.3",
                             "CURRENT_PROJECT_VERSION=42", "DEVELOPMENT_TEAM=TEAM", "archive"):
                self.assertIn(argument, command)
            self.assertNotIn("CODE_SIGNING_ALLOWED=NO", command)
        self.assertEqual(len(self.invoke("archive", "list", "--output", str(output))), 2)

    def test_simulator_slice_never_satisfies_device_archive(self):
        self.slices.return_value = {"sim", "macos"}
        path = self.invoke("archive", "ios", "-c", "Debug", "--derived-data", str(self.root))
        self.initialize.assert_called_once()
        self.build.assert_called_once_with(target="all")
        self.assertIn("Debug", self.run.call_args.args[0])
        self.assertIn("-derivedDataPath", self.run.call_args.args[0])
        self.assertEqual(dist.latest_archive("ios"), path)

    def test_archive_preflight_runs_before_core_and_project(self):
        for changes in ({"XCODE_DEVELOPMENT_TEAM": ""}, {"PROXYCAT_BUILD_NUMBER": "../bad"},
                        {"ASC_KEY_ID": "incomplete"}):
            with self.subTest(changes=changes), patch.dict(os.environ, changes), self.assertRaises(BuildError):
                dist.archive("ios")
        self.run.assert_not_called()
        self.generate.assert_not_called()
        self.slices.assert_not_called()

    def test_archive_info_rejects_path_traversal_simulator_and_mismatched_metadata(self):
        path = make_archive(self.root / "unsafe.xcarchive")
        plist = path / "Info.plist"
        data = plistlib.loads(plist.read_bytes())
        for changes in ({"ApplicationPath": "../../unrelated.app"}, {"CFBundleVersion": "43"}):
            changed = dict(data["ApplicationProperties"], **changes)
            plist.write_bytes(plistlib.dumps({"ApplicationProperties": changed}))
            with self.assertRaises(BuildError):
                dist.archive_info(path)
        plist.write_bytes(plistlib.dumps(data))
        app = Path(dist.archive_info(path)["app"])
        (app / "Info.plist").write_bytes(plistlib.dumps({"DTPlatformName": "iphonesimulator"}))
        with self.assertRaisesRegex(BuildError, "unsupported"):
            dist.archive_info(path)

    def test_clean_retains_per_platform_and_skips_unmanaged_or_redirected_paths(self):
        old, new, mac = dist.archive("ios"), dist.archive("ios"), dist.archive("macos")
        os.utime(old, (1, 1))
        copy = make_archive(old.parent / "manual.xcarchive")
        unrelated = make_archive(old.with_name(old.name.replace("1.2.3", "3.2.1")), bundle="other")
        link = old.with_name(old.name.replace("1.2.3", "5.6.7"))
        link.symlink_to(new)
        broken = old.parent / "bad.xcarchive"
        broken.mkdir()
        self.assertEqual(self.invoke("archive", "clean", "--keep", "1"), [str(old)])
        self.assertFalse(old.exists())
        for path in (copy, link, new, mac, unrelated, broken):
            self.assertTrue(path.exists())
        with self.assertRaises(BuildError):
            dist.clean_archives(keep=-1)
        (self.root / "archives").rename(self.root / "elsewhere")
        (self.root / "archives").symlink_to(self.root / "elsewhere")
        with self.assertRaisesRegex(BuildError, "symbolic link"):
            dist.clean_archives()
        self.assertTrue(new.exists())

    def test_latest_uses_archive_creation_date_even_if_old_bundle_was_touched(self):
        old, new = dist.archive("ios"), dist.archive("ios")
        for year, path in ((2024, old), (2025, new)):
            plist = path / "Info.plist"
            metadata = plistlib.loads(plist.read_bytes())
            metadata["CreationDate"] = datetime(year, 1, 1)
            plist.write_bytes(plistlib.dumps(metadata))
        os.utime(new, (1, 1))
        self.assertEqual(dist.latest_archive("ios"), new)

    def test_rejects_output_inside_archive_even_via_symlink(self):
        path = make_archive(self.root / "ios.xcarchive")
        link = self.root / "link"
        link.symlink_to(path)
        with self.assertRaisesRegex(BuildError, "outside"):
            dist.export("symbols", archive=path, output=link / "dSYMs")
        with self.assertRaisesRegex(BuildError, "outside"):
            dist.export_archive(path, method="app-store-connect", destination="export", output=path)
        self.run.assert_not_called()
        self.assertFalse((path / "dSYMs").exists())

    def test_export_uses_empty_directory_keeps_caller_data_and_maps_ipa_methods(self):
        path = make_archive(self.root / "app.xcarchive")
        sentinel = self.root / "unrelated"
        sentinel.write_text("keep")
        outputs = set()
        for method, expected in (("ad-hoc", "release-testing"), ("development", "debugging"),
                                 ("app-store-connect", "app-store-connect")):
            result = self.invoke("export", "ipa", "--archive", str(path), "--method", method,
                                 "--output", str(self.root))
            self.assertEqual(result.suffix, ".ipa")
            self.assertEqual(result.parent.parent, self.root)
            outputs.add(result.parent)
            self.assertEqual(self.plists[-1], {
                "teamID": "TEAM", "destination": "export", "method": expected,
                "manageAppVersionAndBuildNumber": False, "signingStyle": "automatic",
            })
        self.assertEqual(len(outputs), 3)
        self.assertEqual(sentinel.read_text(), "keep")

    def test_authenticated_validation_and_upload_keep_build_number_and_hide_credentials(self):
        path = make_archive(self.root / "mac.xcarchive", "macos")
        auth = ("-authenticationKeyID", "secret_id", "-authenticationKeyIssuerID", "secret_issuer",
                "-authenticationKeyPath", "/fictitious/private.p8")
        for method, destination in (("validation", "export"), ("app-store-connect", "upload")):
            dist.export_archive(path, method=method, destination=destination, output=self.root,
                                auth_args=auth)
            self.assertEqual(self.plists[-1]["destination"], destination)
            self.assertIs(self.plists[-1]["manageAppVersionAndBuildNumber"], False)
            self.assertEqual(self.run.call_args.args[0][-6:], list(auth))
            self.assertTrue(self.run.call_args.kwargs["quiet"])
            self.assertTrue(self.run.call_args.kwargs["capture"])
        self.run.side_effect = None
        self.run.return_value = subprocess.CompletedProcess([], 1, "error: " + " ".join(auth), "")
        with self.assertRaises(BuildError) as caught:
            dist.export_archive(path, method="validation", destination="export",
                                output=self.root, auth_args=auth)
        for value in auth[1::2]:
            self.assertNotIn(value, str(caught.exception) + self.logs.getvalue())

    def test_key_environment_works_for_archive_and_export_without_reading_key(self):
        key = self.root / "dummy.p8"
        key.touch()
        with patch.dict(os.environ, {"ASC_KEY_ID": "abc", "ASC_ISSUER_ID": "def",
                                     "ASC_KEY_PATH": str(key)}):
            path = dist.archive("ios")
            dist.export("ipa", archive=path)
        for call in self.run.call_args_list:
            self.assertIn(str(key), call.args[0])
            self.assertTrue(call.kwargs["quiet"])

    def test_exports_reject_wrong_platform_team_method_and_missing_symbols(self):
        path = make_archive(self.root / "ios.xcarchive")
        with self.assertRaisesRegex(BuildError, "macos"):
            dist.export("dmg", archive=path)
        with self.assertRaisesRegex(BuildError, "team"):
            dist.export("ipa", archive=path, team="OTHER")
        with self.assertRaisesRegex(BuildError, "upload"):
            dist.export_archive(path, method="development", destination="upload", output=self.root)
        with self.assertRaisesRegex(BuildError, "dSYM"):
            dist.export("symbols", archive=path)
        self.run.assert_not_called()
        (path / "dSYMs/Example.dSYM").mkdir(parents=True)
        result = dist.export("symbols", archive=path)
        self.assertEqual(result.suffix, ".zip")
        self.assertEqual(self.run.call_args.args[0][:-1],
                         ["ditto", "-c", "-k", "--keepParent", path / "dSYMs"])

    def test_mac_store_package_and_developer_id_containers_use_distinct_signers(self):
        path = make_archive(self.root / "mac.xcarchive", "macos")
        self.assertEqual(dist.export("pkg", archive=path).suffix, ".pkg")
        self.assertEqual(self.plists[-1]["method"], "app-store-connect")
        with patch.object(signing, "verify") as verify, patch.object(
            signing, "developer_identity", return_value="FINGERPRINT"
        ) as identity:
            for kind, role in (("pkg", "Installer"), ("dmg", "Application")):
                self.run.reset_mock()
                result = self.invoke("export", kind, "--archive", str(path),
                                     "--method", "developer-id", "--identity", "Cert")
                self.assertEqual(result.suffix, "." + kind)
                self.assertEqual(self.plists[-1]["method"], "developer-id")
                identity.assert_called_with(role, team="TEAM", identity="Cert")
                self.assertTrue(verify.call_args.kwargs["developer_id"])
                commands = [call.args[0] for call in self.run.call_args_list]
                signed = next(cmd for cmd in commands if "--sign" in cmd)
                self.assertIn("FINGERPRINT", signed)
                self.assertIn("--timestamp", signed)
                self.assertEqual(signed[0], "productbuild" if kind == "pkg" else "codesign")
                self.assertEqual(commands[-1][0], "pkgutil" if kind == "pkg" else "codesign")
            self.run.reset_mock()
            dist.export("dmg", archive=path)
            self.assertEqual([c.args[0][0] for c in self.run.call_args_list], ["ditto", "hdiutil"])
            self.assertFalse(verify.call_args.kwargs["developer_id"])
