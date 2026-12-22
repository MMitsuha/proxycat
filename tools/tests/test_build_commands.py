"""Exercise build commands without requiring the Apple or Go toolchains."""

from __future__ import annotations

import io
import os
import plistlib
import subprocess
import sys
import tempfile
import unittest
from contextlib import contextmanager, redirect_stderr, redirect_stdout
from pathlib import Path
from unittest.mock import patch

import build as entrypoint
from tools.proxycat_build import assets, clean, cli, mihomo, project, xcode
from tools.proxycat_build.cli import main
from tools.proxycat_build.config import BUILD_DIR, BuildError


class CompatibilityTests(unittest.TestCase):
    def test_old_spellings_select_the_same_action_and_options(self) -> None:
        parser = cli._parser()
        for old, new in (
            (["all"], ["setup"]),
            (["all-obf"], ["setup", "--obfuscate"]),
            (["libmihomo", "--target", "mac"], ["core", "build", "--target", "macos"]),
            (["libmihomo-obf"], ["core", "build", "--obfuscate"]),
            (["mihomo-init"], ["core", "init"]),
            (["mihomo-upgrade"], ["core", "update"]),
            (["mihomo-checkout", "sim"], ["core", "checkout", "sim"]),
            (["assets"], ["assets", "fetch"]),
            (["assets", "ui"], ["assets", "fetch", "ui"]),
            (["geo-assets"], ["assets", "fetch", "geo"]),
            (["ui-assets"], ["assets", "fetch", "ui"]),
            (["clean-assets"], ["assets", "clean"]),
            (["app-icon", "--output", "a b.png"], ["assets", "icon", "--output", "a b.png"]),
            (["sim", "--scheme", "macos"], ["build", "sim", "--scheme", "macos"]),
            (["build"], ["build", "device"]),
            (["build", "--team", "ABC"], ["build", "device", "--team", "ABC"]),
            (["macos", "--adhoc", "--run"], ["build", "macos", "--adhoc", "--run"]),
        ):
            with self.subTest(old=old):
                self.assertEqual(cli._parse_args(parser, old), parser.parse_args(new))


class DiagnosticTests(unittest.TestCase):
    def test_unsupported_python_reports_the_minimum_version(self) -> None:
        with patch.object(sys, "version_info", (3, 9, 6)), redirect_stderr(io.StringIO()) as err:
            self.assertEqual(entrypoint.main(["version"]), 2)
        self.assertIn("Python 3.10", err.getvalue())

    def test_version_reports_the_overrides_used_by_project_generation(self) -> None:
        env = {
            "PROXYCAT_MARKETING_VERSION": "8.1.0",
            "PROXYCAT_BUILD_NUMBER": "1234",
            "XCODE_DEVELOPMENT_TEAM": "DEVTEAM",
        }
        with patch.dict(os.environ, env), redirect_stdout(io.StringIO()) as out:
            self.assertEqual(main(["version"]), 0)
        for value in env.values():
            self.assertIn(value, out.getvalue())

    def test_doctor_checks_configured_tools_even_when_defaults_are_on_path(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for name in ("python3", "go", "git", "xcodegen", "xcodebuild", "gomobile", "gobind"):
                (root / name).symlink_to(sys.executable)
            env = {"PATH": tmp}
            for name in ("xcodegen", "xcodebuild", "gomobile"):
                tool = root / f"custom-{name}"
                tool.symlink_to(sys.executable)
                env[name.upper()] = os.path.relpath(tool)

            with patch.dict(os.environ, env, clear=True), redirect_stdout(io.StringIO()) as out:
                self.assertEqual(main(["doctor"]), 0)
                for name in ("xcodegen", "xcodebuild", "gomobile"):
                    self.assertIn(str(root / f"custom-{name}"), out.getvalue())

            (root / "custom-gomobile").unlink()
            with patch.dict(os.environ, env, clear=True), redirect_stdout(io.StringIO()) as out:
                self.assertEqual(main(["doctor"]), 1)
                self.assertIn("custom-gomobile", out.getvalue())

    def test_doctor_reports_only_slices_with_a_matching_binary(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "sim").mkdir()
            (root / "sim/binary").touch()
            (root / "Info.plist").write_bytes(plistlib.dumps({"AvailableLibraries": [
                {"SupportedPlatform": "ios", "SupportedPlatformVariant": "simulator",
                 "LibraryIdentifier": "sim", "BinaryPath": "binary"},
                {"SupportedPlatform": "ios", "LibraryIdentifier": "device", "BinaryPath": "absent"},
            ]}))
            with patch.object(mihomo, "XCFRAMEWORK_PATH", root), redirect_stdout(io.StringIO()) as out:
                main(["doctor"])
            line = next(line for line in out.getvalue().splitlines() if "Libmihomo.xcframework" in line)
            self.assertIn("sim", line)
            self.assertNotIn("device", line)


class XcodeCommandTests(unittest.TestCase):
    def setUp(self) -> None:
        env = {
            "XCODEGEN": sys.executable,
            "XCODEBUILD": sys.executable,
            "PROXYCAT_BUILD_NUMBER": "42",
            "XCODE_DEVELOPMENT_TEAM": "ENVTEAM",
            "CONFIGURATION": "Release",
            "SCHEME": "Custom",
            "DEVICE_DESTINATION": "id=device",
            "SIM_DESTINATION": "id=simulator",
        }
        environment = patch.dict(os.environ, env, clear=True)
        environment.start()
        self.addCleanup(environment.stop)
        runner = patch("subprocess.run", return_value=subprocess.CompletedProcess([], 0))
        self.run_tool = runner.start()
        self.addCleanup(runner.stop)

    def test_project_forwards_arguments_after_separator(self) -> None:
        self.assertEqual(main(["project", "--team", "CLI", "--", "--spec", "a b.yml"]), 0)
        (generate,) = self.run_tool.call_args_list
        self.assertEqual(generate.args[0][1:], ["generate", "--spec", "a b.yml"])
        self.assertEqual(generate.kwargs["env"]["XCODE_DEVELOPMENT_TEAM"], "CLI")

    def test_device_uses_cli_overrides_and_keeps_signing_enabled(self) -> None:
        self.assertEqual(main([
            "build", "device", "--team", "CLI", "-c", "Debug",
            "--scheme", "Pcat", "--destination", "id=phone",
        ]), 0)
        generate, build = self.run_tool.call_args_list
        self.assertEqual(generate.kwargs["env"]["XCODE_DEVELOPMENT_TEAM"], "CLI")
        self.assertEqual(build.args[0][1:], [
            "-project", "ProxyCat.xcodeproj", "-scheme", "Pcat",
            "-configuration", "Debug", "-destination", "id=phone", "build",
        ])

    def test_simulator_uses_environment_defaults_and_disables_signing(self) -> None:
        self.assertEqual(main(["build", "sim"]), 0)
        generate, build = self.run_tool.call_args_list
        self.assertEqual(generate.kwargs["env"]["XCODE_DEVELOPMENT_TEAM"], "ENVTEAM")
        self.assertEqual(build.args[0][1:], [
            "-project", "ProxyCat.xcodeproj", "-scheme", "Custom",
            "-configuration", "Release", "-sdk", "iphonesimulator",
            "-destination", "id=simulator", "CODE_SIGN_IDENTITY=",
            "CODE_SIGNING_REQUIRED=NO", "CODE_SIGNING_ALLOWED=NO", "build",
        ])

    def test_invalid_signing_or_install_options_stop_before_building(self) -> None:
        del os.environ["XCODE_DEVELOPMENT_TEAM"]
        with redirect_stderr(io.StringIO()):
            self.assertEqual(main(["build"]), 2)
            self.assertEqual(main(["macos", "--install", "--configuration", "Debug"]), 2)
        self.run_tool.assert_not_called()

    def test_cli_rejects_mixed_platform_and_signing_options(self) -> None:
        for args in (
            ["build", "sim", "--team", "TEAM"],
            ["build", "device", "--adhoc"],
            ["build", "macos", "--unsigned", "--adhoc"],
            ["build", "macos", "--team", "TEAM", "--unsigned"],
            ["setup", "--target", "unknown"],
        ):
            with self.subTest(args=args), redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as err:
                main(args)
            self.assertEqual(err.exception.code, 2)
        self.run_tool.assert_not_called()

    def test_macos_isolates_preview_from_signed_build(self) -> None:
        with patch.object(mihomo, "has_macos_slice", return_value=True):
            self.assertEqual(main(["build", "macos", "--adhoc"]), 0)
            self.assertEqual(main(["macos"]), 0)
        preview_gen, preview, signed_gen, signed = self.run_tool.call_args_list
        self.assertEqual(preview_gen.kwargs["env"]["XCODE_DEVELOPMENT_TEAM"], "")
        self.assertEqual(signed_gen.kwargs["env"]["XCODE_DEVELOPMENT_TEAM"], "ENVTEAM")
        self.assertIn(str(BUILD_DIR / "macos"), preview.args[0])
        self.assertIn(str(BUILD_DIR / "macos-signed"), signed.args[0])
        for setting in ("CODE_SIGN_IDENTITY=-", "CODE_SIGN_ENTITLEMENTS=",
                        "PROXYCAT_MAC_BUNDLE_ID_SUFFIX=.Preview", "PROXYCAT_VPN_ENABLED=NO"):
            self.assertIn(setting, preview.args[0])
            self.assertNotIn(setting, signed.args[0])

    def test_unsigned_ci_build_is_separate_and_cannot_be_installed_or_launched(self) -> None:
        with patch.object(mihomo, "has_macos_slice", return_value=True):
            for option in ("--install", "--run"):
                with redirect_stderr(io.StringIO()):
                    self.assertEqual(main(["build", "macos", "--unsigned", option]), 2)
            self.run_tool.assert_not_called()
            self.assertEqual(main(["build", "macos", "--unsigned", "--derived-data", "out"]), 0)
        generate, build = self.run_tool.call_args_list
        self.assertEqual(generate.kwargs["env"]["XCODE_DEVELOPMENT_TEAM"], "")
        self.assertIn(str(Path.cwd() / "out"), build.args[0])
        self.assertIn("CODE_SIGNING_ALLOWED=NO", build.args[0])
        self.assertNotIn("PROXYCAT_VPN_ENABLED=NO", build.args[0])

    def test_mac_ui_tests_require_preview_signing_but_library_tests_do_not(self) -> None:
        self.assertEqual(main(["test", "macos"]), 0)
        self.assertEqual(main(["test", "macos", "--ui"]), 0)
        library, ui = [call.args[0] for call in self.run_tool.call_args_list]
        self.assertIn("Library", library)
        self.assertIn("CODE_SIGNING_ALLOWED=NO", library)
        self.assertIn("Pcat", ui)
        self.assertIn("-only-testing:PcatUITests", ui)
        self.assertIn("CODE_SIGN_IDENTITY=-", ui)
        self.assertIn("PROXYCAT_VPN_ENABLED=NO", ui)
        self.assertNotIn("CODE_SIGNING_ALLOWED=NO", ui)
        for args in (library, ui):
            self.assertIn("platform=macOS", args)
            self.assertIn("test", args)

    def test_simulator_tests_forward_ci_device_and_result_paths(self) -> None:
        os.environ["SIMULATOR_UDID"] = "test-phone"
        self.assertEqual(main([
            "test", "sim", "--ui", "--derived-data", "ci data", "--result-bundle", "ci.xcresult",
        ]), 0)
        self.assertEqual(main(["test", "sim", "--destination", "id=manual"]), 0)
        ui, library = [call.args[0] for call in self.run_tool.call_args_list]
        self.assertIn("platform=iOS Simulator,id=test-phone", ui)
        self.assertIn(str(Path.cwd() / "ci data"), ui)
        self.assertIn(str(Path.cwd() / "ci.xcresult"), ui)
        self.assertIn("-only-testing:PcatUITests", ui)
        self.assertIn("CODE_SIGNING_ALLOWED=NO", ui)
        self.assertIn("id=manual", library)
        self.assertIn("Library", library)

    def test_simulator_tests_need_a_concrete_destination(self) -> None:
        del os.environ["SIM_DESTINATION"]
        with redirect_stderr(io.StringIO()) as err:
            self.assertEqual(main(["test", "sim"]), 2)
        self.assertIn("--destination", err.getvalue())
        self.run_tool.assert_not_called()

    def test_test_filters_narrow_the_selected_suite(self) -> None:
        self.assertEqual(main([
            "test", "sim", "--ui", "--only", "ProfileNodesUITests/testImportEditAndReopenNode",
            "--only", "SettingsProfilesUITests",
        ]), 0)
        self.assertEqual(main(["test", "macos", "--only", "WidgetStateTests"]), 0)
        ui, library = [call.args[0] for call in self.run_tool.call_args_list]
        self.assertNotIn("-only-testing:PcatUITests", ui)
        self.assertIn("-only-testing:PcatUITests/ProfileNodesUITests/testImportEditAndReopenNode", ui)
        self.assertIn("-only-testing:PcatUITests/SettingsProfilesUITests", ui)
        self.assertIn("-only-testing:LibraryTests/WidgetStateTests", library)


class WorkflowTests(unittest.TestCase):
    def test_snapshots_use_ci_device_and_share_derived_data(self) -> None:
        with (
            patch.dict(os.environ, {"SIMULATOR_UDID": "test-phone"}),
            patch("subprocess.run", return_value=subprocess.CompletedProcess([], 0)) as run,
        ):
            self.assertEqual(main(["test", "snapshots", "--derived-data", "ci-ui"]), 0)
        args = run.call_args.args[0]
        self.assertEqual(Path(args[0]).name, "snapshots.sh")
        self.assertEqual(args[1:], ["test-phone"])
        self.assertEqual(
            run.call_args.kwargs["env"]["PROXYCAT_SNAPSHOT_DERIVED_DATA"], str(Path.cwd() / "ci-ui")
        )

    def test_core_tools_installs_both_commands_at_the_modules_version(self) -> None:
        with (
            patch.object(mihomo, "is_initialized", return_value=True),
            patch.object(mihomo, "require", return_value="go"),
            patch("subprocess.run", return_value=subprocess.CompletedProcess([], 0, "v0.1.2\n")) as run,
        ):
            self.assertEqual(main(["core", "tools"]), 0)
        query, install = run.call_args_list
        self.assertIn("golang.org/x/mobile", query.args[0])
        self.assertEqual(install.args[0], [
            "go", "install", "golang.org/x/mobile/cmd/gomobile@v0.1.2",
            "golang.org/x/mobile/cmd/gobind@v0.1.2",
        ])

    def test_setup_prepares_assets_and_requested_target_before_project(self) -> None:
        steps = []
        with (
            patch.object(mihomo, "initialize", side_effect=lambda: steps.append("init")),
            patch.object(assets, "fetch", side_effect=lambda: steps.append("assets")),
            patch.object(mihomo, "build", side_effect=lambda **kw: steps.append(kw["target"])),
            patch.object(project, "generate", side_effect=lambda **kw: steps.append(kw)),
        ):
            self.assertEqual(main(["setup", "--assets", "--target", "macos", "--team", "ABC"]), 0)
        self.assertEqual(steps, ["init", "assets", "macos", {"team": "ABC", "recreate": True}])

    def test_setup_without_assets_stops_if_the_framework_fails(self) -> None:
        with (
            patch.object(mihomo, "initialize"),
            patch.object(assets, "fetch") as fetch,
            patch.object(mihomo, "build", side_effect=BuildError("bind failed", exit_code=7)),
            patch.object(project, "generate") as generate,
            redirect_stderr(io.StringIO()) as err,
        ):
            self.assertEqual(main(["setup"]), 7)
        self.assertIn("bind failed", err.getvalue())
        fetch.assert_not_called()
        generate.assert_not_called()

    def test_missing_macos_slice_is_rebuilt_before_xcode_runs(self) -> None:
        steps = []
        with (
            patch.object(mihomo, "has_macos_slice", return_value=False),
            patch.object(mihomo, "initialize", side_effect=lambda: steps.append("init")),
            patch.object(mihomo, "build", side_effect=lambda: steps.append("framework")),
            patch.object(xcode, "build_macos", side_effect=lambda **kw: steps.append("app")),
        ):
            self.assertEqual(main(["macos", "--adhoc"]), 0)
        self.assertEqual(steps, ["init", "framework", "app"])

    def test_framework_aliases_preserve_forced_and_optional_obfuscation(self) -> None:
        for command, flags, expected in (
            ("libmihomo", [], None),
            ("libmihomo", ["--obfuscate"], True),
            ("all", ["--no-obfuscate"], False),
            ("all-obf", ["--no-obfuscate"], True),
            ("libmihomo-obf", [], True),
        ):
            with (
                self.subTest(command=command, flags=flags),
                patch.object(mihomo, "initialize") as initialize,
                patch.object(mihomo, "build") as build,
                patch.object(project, "generate") as generate,
            ):
                self.assertEqual(main([command, *flags]), 0)
                build.assert_called_once_with(
                    target="all", obfuscate=expected, garble_flags=None, gomobile=None
                )
                if command in ("all", "all-obf"):
                    initialize.assert_called_once_with()
                    generate.assert_called_once_with(team=None, recreate=True)
                else:
                    initialize.assert_not_called()
                    generate.assert_not_called()

    def test_asset_aliases_fetch_only_the_requested_subset(self) -> None:
        with patch.object(assets, "fetch_geo") as geo, patch.object(assets, "fetch_ui") as ui:
            self.assertEqual(main(["geo-assets"]), 0)
            geo.assert_called_once_with()
            ui.assert_not_called()
            self.assertEqual(main(["ui-assets"]), 0)
            geo.assert_called_once_with()
            ui.assert_called_once_with()

    def test_asset_clean_preserves_other_subset_and_placeholders(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            geo, ui = root / "geo", root / "ui"
            for folder in (geo, ui):
                folder.mkdir()
                (folder / ".gitkeep").touch()
                (folder / "payload").touch()
            with patch.object(assets, "GEO_DIR", geo), patch.object(assets, "UI_DIR", ui):
                self.assertEqual(main(["assets", "clean", "geo"]), 0)
            self.assertTrue((ui / "payload").is_file())
            self.assertTrue((geo / ".gitkeep").is_file())
            self.assertFalse((geo / "payload").exists())

    def test_selective_clean_leaves_unrelated_products_and_go_cache_intact(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for name in ("build", "project", "core"):
                (root / name).mkdir()
            with (
                patch.object(clean, "BUILD_DIR", root / "build"),
                patch.object(clean, "XCODEPROJ_PATH", root / "project"),
                patch.object(clean, "XCFRAMEWORK_PATH", root / "core"),
                patch.object(clean, "run") as run,
            ):
                self.assertEqual(main(["clean", "core"]), 0)
                self.assertEqual({p.name for p in root.iterdir()}, {"build", "project"})
                self.assertEqual(main(["clean"]), 0)
                self.assertEqual(list(root.iterdir()), [])
                run.assert_not_called()
                with patch.object(clean, "require", return_value="go"):
                    self.assertEqual(main(["clean", "--go-cache"]), 0)
                run.assert_called_once_with(["go", "clean", "-cache"], cwd=clean.LIBMIHOMO_DIR)


class FrameworkCommandTests(unittest.TestCase):
    @contextmanager
    def toolchain(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "go.mod").touch()
            for tool in ("go", "git", "gomobile", "local-gomobile", "garble"):
                (root / tool).symlink_to(sys.executable)
            env = {"PATH": tmp, "GOMOBILE": "local-gomobile", "LIBMIHOMO_OBFUSCATE": "1"}
            with (
                patch.dict(os.environ, env, clear=True),
                patch.object(mihomo, "MIHOMO_DIR", root),
                patch.object(mihomo, "XCFRAMEWORK_PATH", root / "Libmihomo.xcframework"),
                patch("subprocess.run", return_value=subprocess.CompletedProcess([], 0, "")) as run,
                redirect_stdout(io.StringIO()),
            ):
                yield root, run

    def test_bind_uses_requested_slices_and_tool_overrides(self) -> None:
        for target, platforms, mac, override in (
            ("all", "ios,iossimulator,macos", True, []),
            ("sim", "iossimulator", False, ["--gomobile", "gomobile"]),
            ("device", "ios", False, []),
            ("mac", "macos", True, []),
            ("release", "ios,macos", True, []),
        ):
            with self.subTest(target=target), self.toolchain() as (root, run):
                args = ["libmihomo", "--target", target, "--no-obfuscate", *override]
                self.assertEqual(main(args), 0)
                bind = run.call_args.args[0]
                tool = "gomobile" if override else "local-gomobile"
                self.assertEqual(bind[:3], [str(root / tool), "bind", f"-target={platforms}"])
                self.assertEqual("-macosversion=14.0" in bind, mac)
                self.assertIn("-tags=with_gvisor with_low_memory", bind)
                self.assertEqual(bind[-3:], [
                    "-o", str(root / "Libmihomo.xcframework"), "github.com/proxycat/libmihomo",
                ])
                self.assertEqual(run.call_args.kwargs["env"]["PATH"], str(root))

    def test_failed_bind_cleans_up_temporary_toolchain(self) -> None:
        with self.toolchain() as (root, run), redirect_stderr(io.StringIO()):
            def fail_bind(argv, **kwargs):
                if argv[1] == "bind":
                    shim = Path(kwargs["env"]["PATH"].split(os.pathsep)[0]) / "go"
                    self.assertTrue(shim.is_file())
                    return subprocess.CompletedProcess(argv, 1)
                return subprocess.CompletedProcess(argv, 0, "")

            run.side_effect = fail_bind
            self.assertEqual(main(["libmihomo"]), 1)
            tool_path = run.call_args.kwargs["env"]["PATH"].split(os.pathsep)[0]
            self.assertFalse(Path(tool_path).exists())
            self.assertEqual(os.environ["PATH"], str(root))
