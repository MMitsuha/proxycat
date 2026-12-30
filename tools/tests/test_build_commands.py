"""Exercise build commands without requiring the Apple or Rust toolchains."""

from __future__ import annotations

import io
import json
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest
from contextlib import ExitStack, redirect_stderr, redirect_stdout
from pathlib import Path
from unittest.mock import patch

import build as entrypoint
from tools.proxycat_build import assets, clean, cli, meow, project, workflows, xcode
from tools.proxycat_build.cli import main
from tools.proxycat_build.config import BUILD_DIR, BuildError


class CompatibilityTests(unittest.TestCase):
    def test_old_spellings_select_the_same_action_and_options(self) -> None:
        parser = cli._parser()
        for old, new in (
            (["all"], ["setup"]),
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

    def test_doctor_checks_configured_tools_and_apple_targets(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for name in ("cargo", "rustc", "rustup", "git", "xcodegen", "xcodebuild", "cmake", "xcrun"):
                (root / name).symlink_to(sys.executable)
            env = {"PATH": tmp}
            for name in ("xcodegen", "xcodebuild", "cargo"):
                tool = root / f"custom-{name}"
                tool.symlink_to(sys.executable)
                env[name.upper()] = os.path.relpath(tool)
            with (
                patch.dict(os.environ, env, clear=True), redirect_stdout(io.StringIO()) as out,
                patch.object(meow, "verify_pin", return_value="a" * 40),
                patch.object(meow, "installed_targets", return_value=set(meow.triples("all"))) as installed,
                patch.object(meow, "available_slices", return_value={"sim"}),
            ):
                self.assertEqual(main(["doctor"]), 0)
                for name in ("xcodegen", "xcodebuild", "cargo"):
                    self.assertIn(str(root / f"custom-{name}"), out.getvalue())
                line = next(line for line in out.getvalue().splitlines() if "MeowCore.xcframework" in line)
                self.assertIn("sim", line)
                self.assertNotIn("device", line)
                installed.return_value = set(meow.triples("release"))
                self.assertEqual(main(["doctor"]), 1)
                self.assertIn("aarch64-apple-ios-sim", out.getvalue())
                self.assertEqual(main(["doctor", "--target", "release"]), 0)
                (root / "custom-cargo").unlink()
                self.assertEqual(main(["doctor", "--target", "release"]), 1)
                self.assertIn("custom-cargo", out.getvalue())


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
        with patch.object(meow, "has_macos_slice", return_value=True):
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
        with patch.object(meow, "has_macos_slice", return_value=True):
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

    def test_core_tools_installs_only_selected_apple_targets(self) -> None:
        with patch.object(meow, "require", return_value="rustup"), patch.object(meow, "run") as run:
            self.assertEqual(main(["core", "tools", "--target", "sim"]), 0)
        self.assertEqual(run.call_args.args[0], [
            "rustup", "target", "add", "aarch64-apple-ios-sim", "x86_64-apple-ios",
        ])

    def test_rust_tests_use_locked_wrapper_and_check_pin_before_cargo(self) -> None:
        with (
            patch.object(workflows, "run") as run, patch.object(workflows, "require", return_value="cargo"),
            patch.object(meow, "verify_pin") as verify,
        ):
            self.assertEqual(main(["test", "rust"]), 0)
            verify.assert_called_once()
            self.assertEqual(run.call_args.args[0], ["cargo", "test", "--locked"])
            self.assertEqual(run.call_args.kwargs["cwd"].name, "libmeow")
            verify.side_effect = BuildError("pin mismatch")
            with redirect_stderr(io.StringIO()):
                self.assertEqual(main(["test", "rust"]), 1)
            run.assert_called_once()

    def test_setup_prepares_assets_and_requested_target_before_project(self) -> None:
        steps = []
        with (
            patch.object(meow, "initialize", side_effect=lambda: steps.append("init")),
            patch.object(assets, "fetch", side_effect=lambda: steps.append("assets")),
            patch.object(meow, "build", side_effect=lambda **kw: steps.append(kw["target"])),
            patch.object(project, "generate", side_effect=lambda **kw: steps.append(kw)),
        ):
            self.assertEqual(main(["setup", "--assets", "--target", "macos", "--team", "ABC"]), 0)
        self.assertEqual(steps, ["init", "assets", "macos", {"team": "ABC", "recreate": True}])

    def test_setup_without_assets_stops_if_the_framework_fails(self) -> None:
        with (
            patch.object(meow, "initialize"),
            patch.object(assets, "fetch") as fetch,
            patch.object(meow, "build", side_effect=BuildError("build failed", exit_code=7)),
            patch.object(project, "generate") as generate,
            redirect_stderr(io.StringIO()) as err,
        ):
            self.assertEqual(main(["setup"]), 7)
        self.assertIn("build failed", err.getvalue())
        fetch.assert_not_called()
        generate.assert_not_called()

    def test_missing_macos_slice_is_rebuilt_before_xcode_runs(self) -> None:
        steps = []
        with (
            patch.object(meow, "has_macos_slice", return_value=False),
            patch.object(meow, "initialize", side_effect=lambda: steps.append("init")),
            patch.object(meow, "build", side_effect=lambda **kw: steps.append(kw["target"])),
            patch.object(xcode, "build_macos", side_effect=lambda **kw: steps.append("app")),
        ):
            self.assertEqual(main(["macos", "--adhoc"]), 0)
        self.assertEqual(steps, ["init", "macos", "app"])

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

    def test_clean_only_removes_local_cargo_outputs_when_requested(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for name in ("build", "project", "core", "libmeow/target"):
                (root / name).mkdir(parents=True)
            with patch.multiple(clean, BUILD_DIR=root / "build", XCODEPROJ_PATH=root / "project",
                                XCFRAMEWORK_PATH=root / "core", LIBMEOW_DIR=root / "libmeow"):
                self.assertEqual(main(["clean", "core"]), 0)
                self.assertEqual({p.name for p in root.iterdir()}, {"build", "project", "libmeow"})
                self.assertEqual(main(["clean"]), 0)
                self.assertTrue((root / "libmeow/target").is_dir())
                self.assertEqual(main(["clean", "--rust-cache"]), 0)
                self.assertEqual(list((root / "libmeow").iterdir()), [])


class FrameworkCommandTests(unittest.TestCase):
    targets = {
        "device": ("aarch64-apple-ios",),
        "sim": ("aarch64-apple-ios-sim", "x86_64-apple-ios"),
        "macos": ("aarch64-apple-darwin", "x86_64-apple-darwin"),
    }

    def setUp(self):
        stack = ExitStack()
        self.addCleanup(stack.close)
        self.root = Path(stack.enter_context(tempfile.TemporaryDirectory()))
        self.lib = self.root / "libmeow"
        self.bundle = self.root / "Frameworks/MeowCore.xcframework"
        self.bundle.mkdir(parents=True)
        (self.bundle / "previous").write_text("working")
        (self.lib / "include").mkdir(parents=True)
        (self.lib / "src").mkdir()
        for name in ("Cargo.toml", "Cargo.lock", "build.rs", "src/lib.rs"):
            (self.lib / name).write_text(name)
        for header in ("proxycat_core.h", "module.modulemap"):
            (self.lib / "include" / header).write_text(header)
        stack.enter_context(patch.dict(os.environ, {
            "IPHONEOS_DEPLOYMENT_TARGET": "19.0", "MACOSX_DEPLOYMENT_TARGET": "25.0",
            "TVOS_DEPLOYMENT_TARGET": "18.0", "SDKROOT": "wrong", "CARGO_TARGET_DIR": "wrong",
        }, clear=True))
        stack.enter_context(redirect_stdout(io.StringIO()))
        stack.enter_context(patch.multiple(meow, ROOT=self.root, LIBMEOW_DIR=self.lib,
                                           XCFRAMEWORK_PATH=self.bundle))
        self.pin = stack.enter_context(patch.object(meow, "verify_pin", return_value="a" * 40))
        stack.enter_context(patch.object(meow.versions, "meow_version", return_value="0.34.1"))
        self.installed = stack.enter_context(patch.object(meow, "installed_targets",
                                                       return_value=set(meow.triples("all"))))
        stack.enter_context(patch.object(meow, "require", side_effect=lambda name, **kw: name))
        self.run = stack.enter_context(patch.object(meow, "run", side_effect=self._tool))
        self.failure = None

    def _tool(self, argv, **kwargs):
        args = list(map(str, argv))
        output = ""
        if self.failure == args[0]:
            raise BuildError("tool failed")
        if args[0] == "cargo":
            triple = args[args.index("--target") + 1]
            target = next(key for key, values in self.targets.items() if triple in values)
            path = self.lib / "target" / triple / "release/libmeowcore.a"
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(target)
        elif args[:3] == ["xcrun", "lipo", "-create"]:
            inputs = [Path(path) for path in args[3:args.index("-output")]]
            self.assertEqual(len(inputs), 2)
            self.assertEqual(inputs[0].read_text(), inputs[1].read_text())
            Path(args[-1]).write_text(inputs[0].read_text())
        elif args[:2] == ["xcodebuild", "-create-xcframework"]:
            staged = Path(args[-1])
            self.assertNotEqual(staged, self.bundle)
            self.assertTrue((self.bundle / "previous").exists())
            entries = []
            for i in range(2, args.index("-output"), 4):
                self.assertEqual(args[i:i+4:2], ["-library", "-headers"])
                binary = Path(args[i+1])
                target = binary.read_text()
                headers = staged / target / "Headers"
                shutil.copytree(args[i+3], headers)
                shutil.copy2(binary, headers.parent / binary.name)
                if self.failure == "headers":
                    (headers / "module.modulemap").unlink()
                entry = {"SupportedPlatform": "macos" if target == "macos" else "ios",
                         "SupportedArchitectures": ["arm64"] if target == "device" else ["arm64", "x86_64"],
                         "LibraryIdentifier": target, "LibraryPath": binary.name, "HeadersPath": "Headers"}
                if target == "sim":
                    entry["SupportedPlatformVariant"] = "simulator"
                entries.append(entry)
            if self.failure == "slice":
                entries.pop()
            (staged / "Info.plist").write_bytes(plistlib.dumps({"AvailableLibraries": entries}))
        elif args[:2] == ["xcrun", "lipo"]:
            target = Path(args[-1]).read_text().splitlines()[0]
            output = "arm64" if target == "device" or self.failure == "arch" else "arm64 x86_64"
        elif args[:2] == ["xcrun", "otool"]:
            target = Path(args[-1]).read_text().splitlines()[0]
            platform = {"device": 2, "sim": 7, "macos": 1}[target]
            minimum = "14.0" if target == "macos" else "17.0"
            if self.failure == "minos":
                minimum = "26.0"
            if self.failure == "sdk":
                platform = 3
            output = f"      cmd LC_BUILD_VERSION\n platform {platform}\n    minos {minimum}\n"
            if self.failure == "legacy":
                output += "      cmd LC_VERSION_MIN_IPHONEOS\n  cmdsize 16\n  version 22.0\n"
        elif args[:2] == ["xcrun", "nm"]:
            self.assertIn("-u", args)
            if self.failure == "private":
                output = "                 U _JSContextGroupSetExecutionTimeLimit\n"
        else:
            raise AssertionError(args)
        return subprocess.CompletedProcess(argv, 0, output, "")

    def test_target_sets_and_dry_runs(self):
        for target, names in {"all": self.targets, "release": ("device", "macos"),
                              **{name: (name,) for name in self.targets}}.items():
            expected = [triple for name in names for triple in self.targets[name]]
            with self.subTest(target=target), redirect_stdout(io.StringIO()) as out:
                self.assertEqual(list(meow.triples(target)), expected)
                self.assertEqual(main(["core", "build", "--target", target, "--dry-run", "--json"]), 0)
                plan = "\n".join(json.loads(out.getvalue())["result"]["steps"])
                self.assertEqual(plan.count("cargo build --locked --release --target"), len(expected))
                for triple in expected:
                    self.assertIn(triple, plan)
                self.assertIn("-create-xcframework", plan)
        self.run.assert_not_called()

    def test_all_builds_five_locked_targets_with_separate_deployment_versions(self):
        self.assertEqual(main(["core", "build"]), 0)
        calls = [c for c in self.run.call_args_list if c.args[0][0] == "cargo"]
        self.assertEqual(len(calls), 5)
        for triple, call in zip(meow.triples("all"), calls):
            self.assertEqual(call.args[0][:6], ["cargo", "build", "--locked", "--release", "--target", triple])
            self.assertEqual(call.kwargs["cwd"], self.lib)
            env = call.kwargs["env"]
            self.assertNotIn("SDKROOT", env)
            self.assertEqual(env["CARGO_TARGET_DIR"], str(self.lib / "target"))
            self.assertEqual({k: v for k, v in env.items() if k.endswith("_DEPLOYMENT_TARGET")},
                             {"MACOSX_DEPLOYMENT_TARGET": "14.0"} if triple.endswith("darwin")
                             else {"IPHONEOS_DEPLOYMENT_TARGET": "17.0"})
        self.assertEqual(meow.available_slices(), set(self.targets))
        self.assertFalse((self.bundle / "previous").exists())
        self.assertEqual(sum("-create" in c.args[0] for c in self.run.call_args_list), 2)

    def test_changed_gitlink_rejects_valid_cached_slices_for_archives_and_packages(self):
        meow.build(target="release")
        meow.verify_distribution("device", "macos")
        self.pin.return_value = "b" * 40
        meow.verify_slices(self.bundle, ("device", "macos"))
        for requested in (("device",), ("macos",), ("device", "macos")):
            with self.subTest(requested=requested), self.assertRaisesRegex(BuildError, "core build"):
                meow.verify_distribution(*requested)

    def test_distribution_requires_matching_wrapper_inputs_and_binary(self):
        meow.build(target="release")
        for file in ("Cargo.toml", "Cargo.lock", "build.rs", "src/lib.rs", "src/nested/mod.rs"):
            path = self.lib / file
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("changed")
            with self.subTest(file=file), self.assertRaisesRegex(BuildError, "core build"):
                meow.verify_distribution("device")
            if file == "src/nested/mod.rs":
                path.unlink()
            else:
                path.write_text(file)
        meow.verify_distribution("device")
        (self.bundle / "device/libmeowcore.a").write_text("device\ndifferent archive")
        meow.verify_slices(self.bundle, ("device",))
        with self.assertRaisesRegex(BuildError, "core build"):
            meow.verify_distribution("device")

    def test_unrecorded_framework_cannot_be_distributed(self):
        meow.build(target="release")
        manifest = self.bundle / "ProxyCatBuild.plist"
        manifest.unlink()
        with self.assertRaisesRegex(BuildError, "core build"):
            meow.verify_distribution("device")
        manifest.write_bytes(b"truncated")
        with self.assertRaisesRegex(BuildError, "core build"):
            meow.verify_distribution("macos")

    def test_inputs_changed_while_building_preserve_previous_bundle(self):
        self.pin.side_effect = ["a" * 40, "b" * 40]
        with self.assertRaisesRegex(BuildError, "changed during"):
            meow.build(target="release")
        self.assertEqual((self.bundle / "previous").read_text(), "working")

    def test_failed_build_or_validation_keeps_previous_xcframework(self):
        for failure in ("cargo", "xcodebuild", "slice", "headers", "arch", "minos", "sdk", "legacy", "private"):
            self.failure = failure
            with self.subTest(failure=failure), self.assertRaises(BuildError):
                meow.build(target="release")
            self.assertEqual((self.bundle / "previous").read_text(), "working")
            self.assertEqual(list(self.bundle.parent.iterdir()), [self.bundle])

    def test_replacement_failure_preserves_previous_bundle(self):
        rename = Path.rename

        def fail_publish(path, destination):
            if path.name == self.bundle.name and destination == self.bundle:
                raise OSError("publication failed")
            return rename(path, destination)

        with patch.object(Path, "rename", fail_publish), self.assertRaisesRegex(OSError, "publication failed"):
            meow.build(target="device")
        self.assertEqual((self.bundle / "previous").read_text(), "working")

    def test_missing_rust_std_stops_before_building(self):
        self.installed.return_value = set(self.targets["device"])
        with self.assertRaisesRegex(BuildError, "core tools"):
            meow.build(target="release")
        self.run.assert_not_called()
        self.assertTrue((self.bundle / "previous").exists())


if __name__ == "__main__":
    unittest.main()
