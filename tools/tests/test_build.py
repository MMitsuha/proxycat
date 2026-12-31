"""Unit tests for the pure helpers in tools.proxycat_build."""

from __future__ import annotations

import http.client
import io
import json
import os
import plistlib
import sys
import tarfile
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest.mock import patch

from tools.proxycat_build import app_icon, assets, meow, process, project, versions, xcode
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

    def test_core_version_uses_the_workspace_package(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            (directory / "Cargo.toml").write_text(
                '[workspace]\n[workspace.package]\nversion = "0.34.1"\n[profile.release]\nversion = "1"\n'
            )
            self.assertEqual(versions.meow_version(directory), "0.34.1")


class AssetPlanTests(unittest.TestCase):
    def test_panel_replacement_only_publishes_complete_assets(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            destination = Path(tmp) / "ui"
            source = Path(tmp) / "new"
            destination.mkdir()
            source.mkdir()
            (destination / ".gitkeep").touch()
            (destination / "index.html").write_text("old")
            (destination / "obsolete").touch()
            with self.assertRaises(BuildError):
                assets._sync_directory(destination, source)
            (source / "index.html").write_text('<script src="./missing.js"></script>')
            with self.assertRaises(BuildError):
                assets._sync_directory(destination, source)
            self.assertEqual((destination / "index.html").read_text(), "old")
            (source / "index.html").write_text("new")
            (source / "static").mkdir()
            with (
                patch.object(assets.shutil, "copytree", side_effect=OSError("disk full")),
                self.assertRaises(BuildError),
            ):
                assets._sync_directory(destination, source)
            self.assertEqual((destination / "index.html").read_text(), "old")
            self.assertTrue((destination / "obsolete").is_file())
            assets._sync_directory(destination, source)
            self.assertFalse((destination / "obsolete").exists())
            self.assertTrue((destination / ".gitkeep").exists())
            self.assertEqual((destination / "index.html").read_text(), "new")
            self.assertTrue((destination / "static").is_dir())
            marker = destination / assets._BUNDLE_SHA256_MARKER
            self.assertTrue(marker.is_file())
            self.assertEqual(len(marker.read_bytes()), 32)
            self.assertEqual(marker.read_bytes(), assets._fingerprint_directory(destination))

    def test_fingerprint_directory_matches_swift_manifest_vector(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "index.html").write_bytes(b"hello")
            (root / "nested").mkdir()
            (root / "nested" / "app.js").write_bytes(b"world")
            expected = "1ffe432ef51426be2e0ca0857d41a46fdece0433b748746c6f9ba9318fc2a67a"

            self.assertEqual(assets._fingerprint_directory(root).hex(), expected)

            # Ignored marker files must not alter the manifest digest.
            (root / ".gitkeep").write_bytes(b"")
            (root / assets._INSTALLED_SHA256_MARKER).write_bytes(b"ignored-installed")
            (root / assets._BUNDLE_SHA256_MARKER).write_bytes(b"ignored-bundle")
            self.assertEqual(assets._fingerprint_directory(root).hex(), expected)

            # Modifying nested content changes the digest.
            (root / "nested" / "app.js").write_bytes(b"world!")
            self.assertNotEqual(assets._fingerprint_directory(root).hex(), expected)

    def test_fingerprint_directory_rejects_symlinks(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            target = root / "index.html"
            target.write_bytes(b"hello")
            (root / "link.html").symlink_to(target)
            with self.assertRaises(BuildError):
                assets._fingerprint_directory(root)

    def test_geo_plan_maps_asn_database(self) -> None:
        plan = assets.geo_plan("https://example.com/geo/")
        pairs = {(remote, local) for remote, local, _ in plan}
        self.assertIn(("GeoLite2-ASN.mmdb", "ASN.mmdb"), pairs)
        self.assertIn(("country.mmdb", "Country.mmdb"), pairs)
        self.assertIn(("geosite.dat", "geosite.dat"), pairs)
        self.assertNotIn(("geoip.dat", "geoip.dat"), pairs)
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
            self.assertFalse(destination.with_name(".destination.bin.tmp").exists())
            self.assertEqual(list(destination.parent.iterdir()), [destination])

    def test_download_stages_hidden_temp_file_and_retries_http_exception(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            destination = Path(tmp) / "Country.mmdb"
            hidden_temp = destination.with_name(".Country.mmdb.tmp")
            visible_temp = destination.with_name("Country.mmdb.tmp")
            staged_files: list[tuple[bool, bool]] = []

            class _FlakyResponse:
                headers: dict[str, str] = {}

                def __init__(self, chunks: list[bytes], fail_with: BaseException | None = None) -> None:
                    self._chunks = iter(chunks)
                    self._fail_with = fail_with

                def __enter__(self):
                    return self

                def __exit__(self, *args):
                    return False

                def read(self, _size: int = -1) -> bytes:
                    try:
                        chunk = next(self._chunks)
                    except StopIteration:
                        if self._fail_with is not None:
                            staged_files.append((hidden_temp.exists(), visible_temp.exists()))
                            raise self._fail_with
                        return b""
                    return chunk

            responses = iter([
                _FlakyResponse([b"partial"], fail_with=http.client.IncompleteRead(b"partial", 4)),
                _FlakyResponse([b"complete"]),
            ])

            def fake_urlopen(_request, timeout=120):
                self.assertFalse(hidden_temp.exists())
                return next(responses)

            with (
                patch.object(assets.urllib.request, "urlopen", side_effect=fake_urlopen),
                patch.object(assets.time, "sleep") as sleep,
                redirect_stderr(io.StringIO()) as err,
            ):
                assets.download("https://example.test/Country.mmdb", destination, attempts=2)

            self.assertEqual(staged_files, [(True, False)])
            self.assertEqual(destination.read_bytes(), b"complete")
            self.assertFalse(hidden_temp.exists())
            self.assertFalse(visible_temp.exists())
            sleep.assert_called_once_with(1)
            self.assertIn("retrying (1/2)", err.getvalue())

            with (
                patch.object(
                    assets.urllib.request,
                    "urlopen",
                    side_effect=http.client.HTTPException("protocol error"),
                ),
                patch.object(assets.time, "sleep"),
                redirect_stderr(io.StringIO()),
                self.assertRaisesRegex(BuildError, "protocol error"),
            ):
                assets.download("https://example.test/Country.mmdb", destination, attempts=2)
            self.assertFalse(hidden_temp.exists())

    def test_download_cleans_up_hidden_temp_file_on_keyboard_interrupt(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            destination = Path(tmp) / "geosite.dat"
            hidden_temp = destination.with_name(".geosite.dat.tmp")

            class _InterruptedResponse:
                headers: dict[str, str] = {}

                def __init__(self) -> None:
                    self._sent = False

                def __enter__(self):
                    return self

                def __exit__(self, *args):
                    return False

                def read(self, _size: int = -1) -> bytes:
                    if not self._sent:
                        self._sent = True
                        return b"partial"
                    raise KeyboardInterrupt()

            with (
                patch.object(assets.urllib.request, "urlopen", return_value=_InterruptedResponse()) as urlopen,
                self.assertRaises(KeyboardInterrupt),
            ):
                assets.download("https://example.test/geosite.dat", destination, attempts=3)

            urlopen.assert_called_once()
            self.assertFalse(destination.exists())
            self.assertFalse(hidden_temp.exists())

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


class XCFrameworkSliceTests(unittest.TestCase):
    def test_macos_slice_requires_both_architectures_headers_and_library(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            framework = Path(tmp)
            library = {
                "SupportedPlatform": "macos", "LibraryIdentifier": "macos-arm64_x86_64",
                "SupportedArchitectures": ["x86_64", "arm64"], "LibraryPath": "libmeowcore.a",
                "HeadersPath": "Headers",
            }
            root = framework / library["LibraryIdentifier"]
            (root / "Headers").mkdir(parents=True)
            plist = framework / "Info.plist"
            plist.write_bytes(plistlib.dumps({"AvailableLibraries": [library]}))
            with patch.object(meow, "XCFRAMEWORK_PATH", framework):
                for name in ["libmeowcore.a", "Headers/proxycat_core.h", "Headers/module.modulemap"]:
                    self.assertFalse(meow.has_macos_slice())
                    (root / name).write_bytes(b"fixture")
                self.assertTrue(meow.has_macos_slice())
                for changes in ({"SupportedArchitectures": ["arm64"]}, {"SupportedPlatform": []},
                                {"LibraryIdentifier": "../other"}, {"HeadersPath": "../Headers"}):
                    plist.write_bytes(plistlib.dumps({"AvailableLibraries": [dict(library, **changes)]}))
                    self.assertFalse(meow.has_macos_slice())

    def test_incomplete_macos_metadata_is_treated_as_a_missing_slice(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            framework = Path(tmp)
            metadata = plistlib.dumps({
                "AvailableLibraries": [
                    {"SupportedPlatform": "macos", "LibraryIdentifier": "macos-arm64"},
                ],
            })
            with patch.object(meow, "XCFRAMEWORK_PATH", framework):
                for contents in (metadata, metadata[:len(metadata) // 2]):
                    with self.subTest(contents=contents):
                        (framework / "Info.plist").write_bytes(contents)
                        self.assertFalse(meow.has_macos_slice())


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
                patch.object(meow, "initialize"),
                patch.object(meow, "build"),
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
    def test_preview_install_preserves_signed_app(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            source = Path(tmp) / "ProxyCat.app"
            (source / "Contents").mkdir(parents=True)
            (source / "Contents/Info.plist").write_bytes(plistlib.dumps({
                "CFBundleIdentifier": "io.proxycat.Pcat.Preview",
            }))
            applications = Path(tmp) / "Applications"
            signed = applications / "ProxyCat.app"
            signed.mkdir(parents=True)
            (signed / "signed").touch()
            with patch.object(xcode, "run", side_effect=lambda args: args[-1].mkdir()):
                installed = xcode.install_macos_app(source, applications)
            self.assertEqual(installed, applications / "ProxyCat Preview.app")
            self.assertTrue((signed / "signed").exists())

    def test_install_requires_an_identifiable_bundle(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            with patch.object(xcode, "run") as copy, self.assertRaises(BuildError):
                xcode.install_macos_app(Path(tmp) / "ProxyCat.app", Path(tmp))
            copy.assert_not_called()

    def test_install_builds_release_and_runs_installed_copy(self) -> None:
        product = Path("build/Release/ProxyCat.app")
        installed = Path("/Applications/ProxyCat.app")
        with (
            patch.object(meow, "has_macos_slice", return_value=True),
            patch.object(xcode, "build_macos", return_value=product) as build,
            patch.object(xcode, "install_macos_app", return_value=installed) as install,
            patch.object(xcode, "open_macos_app") as launch,
        ):
            self.assertEqual(main(["macos", "--install", "--run", "--team", "ABCDE12345"]), 0)
        build.assert_called_once_with(
            configuration="Release", team="ABCDE12345", adhoc=False, unsigned=False, derived_data=None
        )
        install.assert_called_once_with(product)
        launch.assert_called_once_with(installed)

    def test_build_and_run_macos_json_return_app_path(self) -> None:
        product = Path("build/macos/Build/Products/Debug/ProxyCat.app")
        installed = Path("/Applications/ProxyCat Preview.app")
        with (
            patch.object(meow, "has_macos_slice", return_value=True),
            patch.object(xcode, "build_macos", return_value=product),
            patch.object(xcode, "install_macos_app", return_value=installed),
            patch.object(xcode, "open_macos_app"),
        ):
            for argv, expected in (
                (["build", "macos", "--adhoc", "--json"], str(product)),
                (["run", "macos", "--adhoc", "--json"], str(product)),
                (["build", "macos", "--adhoc", "--install", "--json"], str(installed)),
                (["run", "macos", "--adhoc", "--install", "--json"], str(installed)),
            ):
                with self.subTest(argv=argv), redirect_stdout(io.StringIO()) as out, redirect_stderr(io.StringIO()) as err:
                    self.assertEqual(main(argv), 0)
                self.assertEqual(err.getvalue(), "")
                payload = json.loads(out.getvalue())
                self.assertTrue(payload["ok"])
                self.assertEqual(payload["result"], expected)

    @unittest.skipUnless(sys.platform == "darwin", "requires macOS bundle copy and replacement")
    def test_reinstall_replaces_entire_bundle(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            source = Path(tmp) / "ProxyCat.app"
            applications = Path(tmp) / "Applications"
            (source / "Contents").mkdir(parents=True)
            (source / "Contents/Info.plist").write_bytes(plistlib.dumps({
                "CFBundleIdentifier": "io.proxycat.Pcat",
            }))
            applications.mkdir()
            (source / "obsolete").touch()
            installed = xcode.install_macos_app(source, applications)
            self.assertTrue((installed / "obsolete").exists())
            (source / "obsolete").unlink()
            (source / "current").touch()
            xcode.install_macos_app(source, applications)
            self.assertTrue((installed / "current").is_file())
            self.assertFalse((installed / "obsolete").exists())


class CliParserTests(unittest.TestCase):
    def test_relative_tool_survives_workdir_change(self) -> None:
        relative = os.path.relpath(sys.executable)
        with tempfile.TemporaryDirectory() as tmp:
            resolved = process.resolve_tool(relative)
            self.assertTrue(os.path.isabs(resolved))
            self.assertEqual(process.capture([resolved, "-c", "print(42)"], cwd=tmp), "42")

    def test_app_icon_exports_without_touching_xcode_assets(self) -> None:
        self.assertEqual(app_icon.OUT.parent, xcode.BUILD_DIR)
        with patch(
            "tools.proxycat_build.cli.write_app_icon", autospec=True, return_value=Path("preview.png")
        ) as render:
            self.assertEqual(main(["app-icon", "--output", "preview.png"]), 0)
            render.assert_called_once_with(Path("preview.png"))

    def test_core_build_and_tools_target_the_same_platform_sets(self) -> None:
        parser = _parser()
        for action in ("build", "tools"):
            self.assertEqual(parser.parse_args(["core", action]).target, "all")
            for target in ("sim", "device", "macos", "release"):
                self.assertEqual(parser.parse_args(["core", action, "--target", target]).target, target)

    def test_device_build_accepts_team(self) -> None:
        args = _parser().parse_args(["build", "device", "--team", "ABCDE12345"])
        self.assertEqual(args.command, "build")
        self.assertEqual(args.team, "ABCDE12345")


if __name__ == "__main__":
    unittest.main()
