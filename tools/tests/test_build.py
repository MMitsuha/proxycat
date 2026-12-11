"""Unit tests for the pure helpers in tools.proxycat_build."""

from __future__ import annotations

import io
import plistlib
import sys
import tarfile
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from tools.proxycat_build import assets, mihomo, project, versions, xcode
from tools.proxycat_build.cli import _parser, main
from tools.proxycat_build.config import BuildError


class VersionTests(unittest.TestCase):
    def test_marketing_version_reads_file(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "VERSION").write_text("2.3.4\n", encoding="utf-8")
            self.assertEqual(versions.marketing_version(root=root, env={}), "2.3.4")

    def test_marketing_version_env_wins(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "VERSION").write_text("2.3.4\n", encoding="utf-8")
            env = {"PROXYCAT_MARKETING_VERSION": "9.9.9"}
            self.assertEqual(versions.marketing_version(root=root, env=env), "9.9.9")

    def test_build_number_env_override(self) -> None:
        env = {"PROXYCAT_BUILD_NUMBER": "4242"}
        self.assertEqual(versions.build_number(env=env), "4242")

    def test_project_env_sets_team_and_defaults(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "VERSION").write_text("1.2.0\n", encoding="utf-8")
            env = versions.project_env(
                team="ABCDE12345",
                root=root,
                env={"PROXYCAT_BUILD_NUMBER": "7"},
            )
            self.assertEqual(env["PROXYCAT_MARKETING_VERSION"], "1.2.0")
            self.assertEqual(env["PROXYCAT_BUILD_NUMBER"], "7")
            self.assertEqual(env["XCODE_DEVELOPMENT_TEAM"], "ABCDE12345")

    def test_compose_ldflags_keeps_quoted_x_flags(self) -> None:
        flags = versions.compose_ldflags(
            version="v1.2.3",
            build_time="2026-01-02T03:04:05Z",
            wrapper_tag="with_gvisor with_low_memory +public",
            mihomo_commit="abc123",
            wrapper_commit="def456",
        )
        self.assertIn("-s -w", flags)
        self.assertIn("-X 'github.com/metacubex/mihomo/constant.Version=v1.2.3'", flags)
        self.assertIn("wrapperBuildTag=with_gvisor with_low_memory +public", flags)
        self.assertIn("mihomoCommit=abc123", flags)
        self.assertIn("wrapperCommit=def456", flags)


class AssetPlanTests(unittest.TestCase):
    def test_geo_plan_maps_asn_database(self) -> None:
        plan = assets.geo_plan("https://example.com/geo/")
        pairs = {(remote, local) for remote, local, _ in plan}
        self.assertIn(("GeoLite2-ASN.mmdb", "ASN.mmdb"), pairs)
        self.assertIn(("geoip.dat", "geoip.dat"), pairs)
        for remote, _, url in plan:
            self.assertEqual(url, f"https://example.com/geo/{remote}")

    def test_download_file_url_replaces_destination(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            source = root / "source.bin"
            source.write_bytes(b"payload")
            destination = root / "nested" / "destination.bin"
            assets.download(source.as_uri(), destination)
            self.assertEqual(destination.read_bytes(), b"payload")
            self.assertFalse(destination.with_name("destination.bin.tmp").exists())

    def test_tarball_extraction_rejects_path_traversal(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            archive = root / "evil.tgz"
            with tarfile.open(archive, "w:gz") as tar:
                info = tarfile.TarInfo("../escaped.txt")
                data = b"nope"
                info.size = len(data)
                tar.addfile(info, io.BytesIO(data))
            with self.assertRaises(BuildError):
                assets._extract_tarball(archive, root / "out")

    def test_tarball_extraction_roundtrip(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            archive = root / "ui.tgz"
            with tarfile.open(archive, "w:gz") as tar:
                info = tarfile.TarInfo("dist/index.html")
                data = b"<html></html>"
                info.size = len(data)
                tar.addfile(info, io.BytesIO(data))
            destination = root / "out"
            assets._extract_tarball(archive, destination)
            self.assertEqual(
                (destination / "dist" / "index.html").read_bytes(), b"<html></html>"
            )


class GarbleTests(unittest.TestCase):
    def test_parse_garble_flags(self) -> None:
        self.assertEqual(
            mihomo.parse_garble_flags("  -literals   -tiny "),
            ["-literals", "-tiny"],
        )
        self.assertEqual(mihomo.parse_garble_flags(None), [])


class XCFrameworkSliceTests(unittest.TestCase):
    def test_macos_slice_requires_a_binary_on_disk(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            framework = Path(tmp)
            binary = framework / "macos-arm64_x86_64/Libmihomo.framework/Versions/A/Libmihomo"
            binary.parent.mkdir(parents=True)
            (framework / "Info.plist").write_bytes(plistlib.dumps({
                "AvailableLibraries": [
                    {
                        "SupportedPlatform": "macos",
                        "LibraryIdentifier": "macos-arm64_x86_64",
                        "BinaryPath": "Libmihomo.framework/Versions/A/Libmihomo",
                    },
                ],
            }))
            with patch.object(mihomo, "XCFRAMEWORK_PATH", framework):
                self.assertFalse(mihomo.has_macos_slice())
                binary.touch()
                self.assertTrue(mihomo.has_macos_slice())

    def test_incomplete_macos_metadata_is_treated_as_a_missing_slice(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            framework = Path(tmp)
            metadata = plistlib.dumps({
                "AvailableLibraries": [
                    {"SupportedPlatform": "macos", "LibraryIdentifier": "macos-arm64"},
                ],
            })
            with patch.object(mihomo, "XCFRAMEWORK_PATH", framework):
                for contents in (metadata, metadata[:len(metadata) // 2]):
                    with self.subTest(contents=contents):
                        (framework / "Info.plist").write_bytes(contents)
                        self.assertFalse(mihomo.has_macos_slice())


class ProjectGenerationTests(unittest.TestCase):
    def test_all_recreates_project_and_preserves_user_settings(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            bundle = root / "ProxyCat.xcodeproj"
            (root / "project.yml").touch()
            old = bundle / "xcshareddata/xcschemes/Removed.xcscheme"
            old.parent.mkdir(parents=True)
            old.touch()
            personal = bundle / "xcuserdata/dev.xcuserdatad/xcdebugger/Breakpoints_v2.xcbkptlist"
            personal.parent.mkdir(parents=True)
            personal.write_text("breakpoints")

            def generate(*args, **kwargs):
                self.assertFalse(old.exists())
                (bundle / "project.pbxproj").write_text("new")

            with (
                patch.object(mihomo, "initialize"),
                patch.object(mihomo, "build"),
                patch.object(project, "ROOT", root),
                patch.object(project, "XCODEPROJ_PATH", bundle),
                patch.object(project, "require", return_value="xcodegen"),
                patch.object(project, "project_env", return_value={
                    "PROXYCAT_MARKETING_VERSION": "1.0",
                    "PROXYCAT_BUILD_NUMBER": "1",
                    "XCODE_DEVELOPMENT_TEAM": "",
                }),
                patch.object(project, "run", side_effect=generate),
            ):
                self.assertEqual(main(["all"]), 0)
            self.assertEqual((bundle / "project.pbxproj").read_text(), "new")
            self.assertEqual(personal.read_text(), "breakpoints")

    def test_failed_recreation_restores_previous_project(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            bundle = Path(tmp) / "ProxyCat.xcodeproj"
            bundle.mkdir()
            project_file = bundle / "project.pbxproj"
            project_file.write_text("old")
            with self.assertRaises(BuildError), project._fresh_project(bundle):
                bundle.mkdir()
                project_file.write_text("incomplete")
                raise BuildError("generation failed")
            self.assertEqual(project_file.read_text(), "old")


class MacOSInstallTests(unittest.TestCase):
    def test_install_builds_release_and_runs_installed_copy(self) -> None:
        product = Path("build/Release/ProxyCat.app")
        installed = Path("/Applications/ProxyCat.app")
        with (
            patch.object(mihomo, "has_macos_slice", return_value=True),
            patch.object(xcode, "build_macos", return_value=product) as build,
            patch.object(xcode, "install_macos_app", return_value=installed) as install,
            patch.object(xcode, "open_macos_app") as launch,
        ):
            self.assertEqual(main(["macos", "--install", "--run", "--team", "ABCDE12345"]), 0)
        build.assert_called_once_with(configuration="Release", team="ABCDE12345", adhoc=False)
        install.assert_called_once_with(product)
        launch.assert_called_once_with(installed)

    @unittest.skipUnless(sys.platform == "darwin", "requires macOS bundle copy and replacement")
    def test_reinstall_replaces_entire_bundle(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            source = Path(tmp) / "ProxyCat.app"
            applications = Path(tmp) / "Applications"
            source.mkdir()
            applications.mkdir()
            (source / "obsolete").touch()
            installed = xcode.install_macos_app(source, applications)
            self.assertTrue((installed / "obsolete").exists())
            (source / "obsolete").unlink()
            (source / "current").touch()
            xcode.install_macos_app(source, applications)
            self.assertEqual(list(installed.iterdir()), [installed / "current"])


class CliParserTests(unittest.TestCase):
    def test_libmihomo_options(self) -> None:
        args = _parser().parse_args(
            ["libmihomo", "--target", "sim", "--obfuscate", "--garble-flags=-literals"]
        )
        self.assertEqual(args.command, "libmihomo")
        self.assertEqual(args.target, "sim")
        self.assertTrue(args.obfuscate)
        self.assertEqual(args.garble_flags, "-literals")

    def test_obfuscation_defaults_to_env(self) -> None:
        args = _parser().parse_args(["libmihomo"])
        self.assertIsNone(args.obfuscate)

    def test_build_requires_no_positional(self) -> None:
        args = _parser().parse_args(["build", "--team", "ABCDE12345"])
        self.assertEqual(args.command, "build")
        self.assertEqual(args.team, "ABCDE12345")


if __name__ == "__main__":
    unittest.main()
