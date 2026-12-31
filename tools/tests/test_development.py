"""Exercise Apple command lines using isolated bundles and synthetic device inventories."""

from __future__ import annotations

import io
import json
import os
import plistlib
import subprocess
import tempfile
import unittest
from contextlib import ExitStack, redirect_stderr, redirect_stdout
from pathlib import Path
from unittest.mock import call, patch

from tools.proxycat_build import development as dev
from tools.proxycat_build.config import BuildError
from tools.proxycat_build.output import Display, display
from tools.tests.support import command_runner


def _simulator(udid: str, state: str = "Shutdown") -> dict:
    return {"udid": udid, "name": "iPhone Test", "state": state, "isAvailable": True}


def _phone(udid: str, state: str = "connected") -> dict:
    return {
        "identifier": "core-device-id",
        "hardwareProperties": {"udid": udid, "platform": "iOS", "reality": "physical"},
        "deviceProperties": {"name": "Test Phone", "osVersionNumber": "26.1"},
        "connectionProperties": {"pairingState": "paired", "tunnelState": state},
    }


class DevelopmentTests(unittest.TestCase):
    def setUp(self) -> None:
        stack = ExitStack()
        self.addCleanup(stack.close)
        self.root = Path(stack.enter_context(tempfile.TemporaryDirectory()))
        stack.enter_context(redirect_stdout(io.StringIO()))
        stack.enter_context(patch.dict(os.environ, {}, clear=True))
        stack.enter_context(patch.object(dev, "BUILD_DIR", self.root))
        stack.enter_context(patch("subprocess.run", side_effect=AssertionError("unexpected command")))
        self.simulators = [_simulator("SIM-A"), _simulator("SIM-B", "Booted")]
        self.phones = [_phone("IOS-A"), _phone("OFFLINE", "unavailable")]
        self.run = stack.enter_context(patch.object(dev, "run", side_effect=self._tool))
        self.build = stack.enter_context(patch.object(dev.xcode, "build_ios"))
        self.ui = stack.enter_context(patch.object(dev.xcode, "test"))
        self._invoke = command_runner(dev.register)

    def _tool(self, argv, **kwargs):
        stdout = ""
        if argv[:3] == ["xcrun", "simctl", "list"]:
            stdout = json.dumps({"devices": {
                "com.apple.CoreSimulator.SimRuntime.iOS-26-1": self.simulators,
                "com.apple.CoreSimulator.SimRuntime.watchOS-26-1": [_simulator("WATCH")],
            }})
        elif argv[:4] == ["xcrun", "devicectl", "list", "devices"]:
            path = argv[argv.index("--json-output") + 1]
            path.write_text(json.dumps({"result": {"devices": self.phones}}))
        elif argv[:4] == ["xcrun", "xcresulttool", "export", "attachments"]:
            path = argv[argv.index("--output-path") + 1]
            path.mkdir()
            for file in ("manifest.json", "one.png", "two.heic", "other.txt"):
                (path / file).touch()
        elif "show" in argv:
            stdout = "log line\n"
        return subprocess.CompletedProcess(argv, 0, stdout, "")

    def _app(self, folder: str, identifier: str = "io.proxycat.Pcat") -> Path:
        app = self.root / folder / "ProxyCat.app"
        plist = app / ("Contents/Info.plist" if folder == "mac" else "Info.plist")
        plist.parent.mkdir(parents=True)
        plist.write_bytes(plistlib.dumps({"CFBundleIdentifier": identifier}))
        return app

    def test_devices_exclude_unavailable_non_ios_and_virtual_hardware(self) -> None:
        self.simulators.append(dict(_simulator("OLD"), isAvailable=False))
        virtual = _phone("VIRTUAL")
        virtual["hardwareProperties"]["reality"] = "virtual"
        self.phones.append(virtual)
        self.assertEqual([d["udid"] for d in self._invoke("devices")], ["SIM-A", "SIM-B", "IOS-A"])
        self.run.reset_mock()
        self.assertEqual(len(self._invoke("devices", "sim")), 2)
        self.run.assert_called_once()

    def test_devices_sort_ios_simulators_by_numeric_runtime_version(self) -> None:
        self.run.side_effect = None
        self.run.return_value = subprocess.CompletedProcess(
            [], 0, json.dumps({"devices": {
                "com.apple.CoreSimulator.SimRuntime.iOS-18-5": [_simulator("OLD")],
                "com.apple.CoreSimulator.SimRuntime.iOS-26-5": [_simulator("MID")],
                "com.apple.CoreSimulator.SimRuntime.iOS-26-10": [_simulator("NEW")],
            }}), "",
        )
        self.assertEqual([d["udid"] for d in self._invoke("devices", "sim")], ["NEW", "MID", "OLD"])

    def test_ambiguous_names_duplicate_booted_and_unknown_devices_stop_before_build(self) -> None:
        self.simulators[0]["state"] = "Booted"
        self.phones.append(_phone("IOS-B"))
        for args in (("sim",), ("sim", "--device", "iPhone Test"), ("sim", "--device", "missing"),
                     ("sim", "--device", ""),
                     ("device", "--team", "TEAM"), ("device", "--team", "TEAM", "--device", "OFFLINE")):
            with self.subTest(args=args), self.assertRaisesRegex(BuildError, "--device"):
                self._invoke("run", *args)
        self.build.assert_not_called()

    def test_simulator_build_and_launch_target_the_same_udid(self) -> None:
        app = self._app("run-sim/Build/Products/Debug-iphonesimulator")
        self.assertEqual(self._invoke("run", "sim"), app)
        self.assertEqual(self.build.call_args.kwargs["destination"], "platform=iOS Simulator,id=SIM-B")
        self.assertEqual(self.run.call_args_list[1:], [
            call(["xcrun", "simctl", "bootstatus", "SIM-B", "-b"]),
            call(["xcrun", "simctl", "install", "SIM-B", app]),
            call(["xcrun", "simctl", "launch", "--terminate-running-process", "SIM-B", "io.proxycat.Pcat"]),
        ])

    def test_device_build_uses_hardware_udid_and_explicit_overrides(self) -> None:
        os.environ["DEVICE_UDID"] = "OTHER"
        self.phones.append(_phone("OTHER"))
        app = self._app("custom path/Build/Products/Release-iphoneos")
        self._invoke("run", "device", "--team", "TEAM", "--device", "IOS-A",
                     "--derived-data", str(self.root / "custom path"), "-c", "Release")
        self.build.assert_called_once_with(
            simulator=False, team="TEAM", configuration="Release", scheme="Pcat",
            destination="platform=iOS,id=IOS-A", derived_data=self.root / "custom path",
        )
        self.assertEqual(self.run.call_args_list[1:], [
            call(["xcrun", "devicectl", "device", "install", "app", "--device", "IOS-A", app]),
            call(["xcrun", "devicectl", "device", "process", "launch",
                  "--device", "IOS-A", "--terminate-existing", "io.proxycat.Pcat"]),
        ])

    def test_invalid_inventory_and_missing_or_unrelated_apps_are_actionable(self) -> None:
        with self.assertRaisesRegex(BuildError, "--team"):
            self._invoke("run", "device")
        self.run.assert_not_called()
        with self.assertRaisesRegex(BuildError, "could not identify"):
            self._invoke("run", "sim")
        self._app("run-sim/Build/Products/Debug-iphonesimulator", "example.other")
        with self.assertRaisesRegex(BuildError, "unexpected"):
            self._invoke("run", "sim")
        self.assertFalse(any("install" in c.args[0] for c in self.run.call_args_list))
        self.run.side_effect = None
        self.run.return_value.stdout = "not json"
        with self.assertRaisesRegex(BuildError, "simctl"):
            self._invoke("devices", "sim")

    def test_mac_open_existing_and_build_then_run_are_distinct(self) -> None:
        app = self._app("mac", "io.proxycat.Pcat.Preview")
        installed = self.root / "ProxyCat Preview.app"
        with (
            patch.object(dev.workflows, "build_macos") as build,
            patch.object(dev.xcode, "install_macos_app", return_value=installed) as install,
            patch.object(dev.xcode, "open_macos_app") as launch,
        ):
            self.assertEqual(self._invoke("run", "macos", "--app", str(app), "--install"), installed)
            install.assert_called_once_with(app)
            launch.assert_called_once_with(installed)
            with self.assertRaisesRegex(BuildError, "--app"):
                self._invoke("run", "macos", "--app", str(app), "--adhoc")
            build.assert_not_called()
            build.return_value = installed
            self.assertEqual(self._invoke("run", "macos", "--adhoc", "--install"), installed)
            build.assert_called_once_with(configuration=None, team=None, adhoc=True, unsigned=False,
                                          derived_data=None, install=True, launch=True)

    def test_simulator_logs_respect_the_environment_and_stream_filter(self) -> None:
        self.simulators[0]["state"] = "Booted"
        os.environ["SIMULATOR_UDID"] = "SIM-A"
        self._invoke("logs", "sim", "--target", "extension", "--follow")
        self.run.assert_called_with(["xcrun", "simctl", "spawn", "SIM-A", "log", "stream",
                                     "--level", "debug", "--style", "compact", "--predicate",
                                     'process == "PcatExtension"'])

    def test_simulator_logs_do_not_boot_a_shutdown_simulator(self) -> None:
        with self.assertRaisesRegex(BuildError, "booted simulator"):
            self._invoke("logs", "sim", "--device", "SIM-A")
        self.run.assert_called_once()

    def test_live_logs_cannot_be_buffered_indefinitely(self) -> None:
        for mode in (Display(json=True), Display(quiet=True)):
            token = display.set(mode)
            try:
                with self.assertRaisesRegex(BuildError, "live output"):
                    self._invoke("logs", "macos", "--follow")
            finally:
                display.reset(token)
        self.run.assert_not_called()

    def test_logs_filter_apps_and_clean_up_the_device_archive(self) -> None:
        self.assertEqual(self._invoke("logs", "macos", "--target", "app"), ["log line"])
        argv = self.run.call_args.args[0]
        self.assertEqual(argv[:2], ["/usr/bin/log", "show"])
        self.assertEqual(argv[-3:], ['process == "ProxyCat"', "--last", "5m"])
        self._invoke("logs", "device", "--last", "30s")
        collect, show = [c.args[0] for c in self.run.call_args_list[-2:]]
        self.assertEqual(collect[:6], ["/usr/bin/log", "collect", "--device-udid", "IOS-A", "--last", "30s"])
        self.assertEqual(collect[7], 'process == "ProxyCat" OR process == "PcatExtension"')
        self.assertEqual(show[-2:], ["--archive", collect[-1]])
        self.assertFalse(collect[-1].parent.exists())

    def test_unsupported_logs_options_fail_before_device_selection(self) -> None:
        for args in (("macos", "--device", "OTHER"), ("device", "--follow"), ("sim", "--last", "-1")):
            with self.subTest(args=args), self.assertRaises(BuildError):
                self._invoke("logs", *args)
        with redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
            self._invoke("logs", "macos", "--last", "5m", "--follow")
        self.run.assert_not_called()

    def test_screenshots_keep_separate_runs_with_default_and_explicit_test_lists(self) -> None:
        result = self._invoke("screenshots")
        bundle = Path(result["result_bundle"])
        self.assertEqual(bundle.parent.parent, self.root / "screenshots")
        self.assertEqual([Path(p).name for p in result["images"]], ["one.png", "two.heic"])
        self.assertEqual(self.ui.call_args.kwargs["only"], [
            "ProfileNodesUITests/testOptionControlsLeaveSpaceForRemoval",
            "MitmProfileConfigUITests/testProfileScopedModulesReorderReviewAndPersist",
        ])
        self.run.assert_called_with(["xcrun", "xcresulttool", "export", "attachments",
                                     "--path", bundle, "--output-path", bundle.parent / "attachments"])
        other = self._invoke("screenshots", "--device", "SIM-A", "--output", str(self.root / "screenshots"),
                             "--only", "Suite/testA", "--only", "Suite/testB", "--derived-data", str(self.root))
        self.assertNotEqual(result["result_bundle"], other["result_bundle"])
        self.ui.assert_called_with(simulator=True, ui=True, only=["Suite/testA", "Suite/testB"],
                                   destination="platform=iOS Simulator,id=SIM-A", derived_data=self.root,
                                   result_bundle=Path(other["result_bundle"]))
        self.assertTrue(all(Path(p).exists() for p in result["images"]))

    def test_no_image_attachments_is_an_error(self) -> None:
        with patch.object(dev, "_select", return_value="SIM"):
            self.run.side_effect = None
            with self.assertRaisesRegex(BuildError, "no screenshots"):
                self._invoke("screenshots", "--only", "NoImages")

    def test_an_incomplete_default_batch_reports_the_result_bundle(self) -> None:
        def export_one(argv):
            images = argv[-1]
            images.mkdir()
            (images / "only.png").touch()

        with patch.object(dev, "_select", return_value="SIM"):
            self.run.side_effect = export_one
            with self.assertRaisesRegex(BuildError, "incomplete.*Tests.xcresult"):
                self._invoke("screenshots")
