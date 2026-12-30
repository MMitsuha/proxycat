"""GitHub packages must be usable without a signing team and clearly labeled."""

import io
import plistlib
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest.mock import patch
from zipfile import ZipFile

from tools.proxycat_build import cli, distribution, github_packages, xcode
from tools.proxycat_build.config import BuildError


def write_ipa(path, *, platform="iphoneos", version="1.2.3", profile=False, widget=True):
    root = "Payload/ProxyCat.app/"
    meta = {
        "CFBundleIdentifier": "io.proxycat.Pcat", "DTPlatformName": platform,
        "CFBundleShortVersionString": version, "CFBundleVersion": "42",
        "CFBundleExecutable": "ProxyCat",
    }
    with ZipFile(path, "w") as archive:
        archive.writestr(root + "Info.plist", plistlib.dumps(meta))
        archive.writestr(root + "ProxyCat", b"ios binary")
        if profile:
            archive.writestr(root + "embedded.mobileprovision", b"profile")
        for name in ("PcatControl", "PcatWidget", "PcatExtension"):
            if name == "PcatWidget" and not widget:
                continue
            extension = root + f"PlugIns/{name}.appex/"
            attributes = {**meta, "CFBundleIdentifier": f"io.proxycat.Pcat.{name}",
                          "CFBundleExecutable": name}
            archive.writestr(extension + "Info.plist", plistlib.dumps(attributes))
            archive.writestr(extension + name, b"extension binary")


class PackageTests(unittest.TestCase):
    def test_release_requires_verified_device_and_macos_slices_and_complete_assets(self):
        with (
            patch.object(github_packages.meow, "available_slices", return_value={"sim", "macos"}) as slices,
            patch.object(github_packages.meow, "verify_distribution") as verify,
            patch.object(github_packages, "nonempty_file", return_value=True) as asset,
        ):
            with self.assertRaisesRegex(BuildError, "setup --target release --assets"):
                github_packages._check_inputs()
            slices.return_value = {"device", "macos"}
            asset.return_value = False
            with self.assertRaisesRegex(BuildError, "missing release inputs"):
                github_packages._check_inputs()
            verify.assert_not_called()
            asset.return_value = True
            github_packages._check_inputs()
            verify.assert_called_once_with("device", "macos")

    def test_ipa_requires_unsigned_device_build_with_all_extensions(self):
        with tempfile.TemporaryDirectory() as tmp:
            ipa = Path(tmp) / "ProxyCat.ipa"
            write_ipa(ipa)
            github_packages.verify_ipa(ipa, "1.2.3", "42")
            for change in ({"platform": "iphonesimulator"}, {"version": "1.2.4"},
                           {"profile": True}, {"widget": False}):
                write_ipa(ipa, **change)
                with self.subTest(change=change), self.assertRaises(BuildError):
                    github_packages.verify_ipa(ipa, "1.2.3", "42")
            ipa.write_bytes(b"broken")
            with self.assertRaises(BuildError):
                github_packages.verify_ipa(ipa, "1.2.3", "42")

    def test_preview_requires_isolated_identifier_and_disabled_vpn(self):
        with tempfile.TemporaryDirectory() as tmp:
            app = Path(tmp) / "ProxyCat.app"
            plist = app / "Contents/Info.plist"
            plist.parent.mkdir(parents=True)
            meta = {
                "CFBundleIdentifier": "io.proxycat.Pcat.Preview", "ProxyCatVPNEnabled": "NO",
                "CFBundleShortVersionString": "1.2.3", "CFBundleVersion": "42",
            }
            plist.write_bytes(plistlib.dumps(meta))
            github_packages.verify_preview(app, "1.2.3", "42")
            for change in ({"CFBundleIdentifier": "io.proxycat.Pcat"}, {"ProxyCatVPNEnabled": "YES"},
                           {"ProxyCatVPNEnabled": ""}, {"CFBundleVersion": "43"}):
                plist.write_bytes(plistlib.dumps({**meta, **change}))
                with self.subTest(change=change), self.assertRaises(BuildError):
                    github_packages.verify_preview(app, "1.2.3", "42")

    def test_unsigned_build_never_uses_apple_authentication(self):
        with (
            patch.object(xcode.project, "generate") as generate,
            patch.object(xcode, "require", return_value="xcodebuild"),
            patch.object(xcode, "run") as run,
        ):
            xcode.archive_unsigned_ios(Path("output.xcarchive"), Path("dd"))
        generate.assert_called_once_with(team="")
        argv = run.call_args.args[0]
        for arg in ("Release", "archive", "generic/platform=iOS", "CODE_SIGNING_ALLOWED=NO",
                    "CODE_SIGNING_REQUIRED=NO", "DEVELOPMENT_TEAM="):
            self.assertIn(arg, argv)
        self.assertNotIn("-allowProvisioningUpdates", argv)

    def test_second_platform_failure_leaves_no_publishable_pair(self):
        with (
            tempfile.TemporaryDirectory() as tmp,
            patch.object(github_packages, "_ipa", side_effect=lambda path, *args: path.write_bytes(b"ipa")),
            patch.object(github_packages, "_dmg", side_effect=BuildError("disk full")),
            patch.object(github_packages, "_check_inputs"),
            redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()),
        ):
            out = Path(tmp) / "packages"
            self.assertEqual(cli.main(["release", "package", "--output", str(out)]), 1)
            self.assertFalse(out.exists())

    def test_rejects_overwriting_previous_output(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(github_packages, "_ipa") as build:
            output = Path(tmp) / "packages"
            output.mkdir()
            previous = output / "previous"
            previous.write_bytes(b"keep")
            with self.assertRaises(BuildError):
                github_packages.build("1.2.3", output=output)
            self.assertEqual(previous.read_bytes(), b"keep")
            build.assert_not_called()

    def test_preview_dmg_has_its_own_app_name(self):
        calls = []
        def record(argv):
            if argv[0] == "hdiutil":
                self.assertTrue((Path(argv[argv.index("-srcfolder") + 1]) / "Applications").is_symlink())
            calls.append(argv)
        with patch.object(distribution, "require", side_effect=str), patch.object(distribution, "run", side_effect=record):
            distribution.create_dmg(Path("ProxyCat.app"), Path("Preview.dmg"), name="ProxyCat Preview")
        self.assertEqual(calls[0][-1].name, "ProxyCat Preview.app")
        self.assertIn("ProxyCat Preview", calls[1])
