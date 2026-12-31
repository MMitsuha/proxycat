import json
import os
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from tools import ci_simulator
from tools.proxycat_build import simulators
from tools.proxycat_build.config import ROOT, BuildError


class SimulatorTests(unittest.TestCase):
    def setUp(self):
        self.runtime = "com.apple.CoreSimulator.SimRuntime.iOS-26-5"
        self.listing = {
            "runtimes": [{
                "identifier": self.runtime,
                "version": "26.5",
                "isAvailable": True,
                "supportedDeviceTypes": [
                    {"identifier": "other", "name": "iPhone 17", "productFamily": "iPhone"},
                    {"identifier": "pro", "name": "iPhone 17 Pro", "productFamily": "iPhone"},
                ],
            }],
            "devices": {self.runtime: [
                {"deviceTypeIdentifier": "other", "isAvailable": True, "udid": "A"},
                {"deviceTypeIdentifier": "pro", "isAvailable": True, "udid": "B"},
            ]},
        }

    def test_prefers_baseline_but_accepts_another_available_phone(self):
        self.assertEqual(ci_simulator.select_iphone(self.listing), "B")
        self.listing["devices"][self.runtime][1]["isAvailable"] = False
        self.assertEqual(ci_simulator.select_iphone(self.listing), "A")

    @patch("builtins.print")
    @patch("tools.ci_simulator.subprocess.run")
    @patch("tools.ci_simulator.inventory")
    def test_downloads_requested_runtime_even_when_another_is_available(self, inventory, download, output):
        newer = dict(self.listing["runtimes"][0], version="27.2")
        inventory.side_effect = [dict(self.listing, runtimes=[newer]), self.listing]
        ci_simulator.main("26.5")
        self.assertEqual(download.call_args.args[0][-2:], ["-buildVersion", "26.5"])
        output.assert_called_once_with("SIMULATOR_UDID=B")

    @patch("tools.ci_simulator.subprocess.check_output", return_value="C\n")
    def test_creates_phone_on_empty_runtime(self, create):
        self.listing["devices"] = {}
        self.assertEqual(ci_simulator.select_iphone(self.listing), "C")
        create.assert_called_once_with(
            ["xcrun", "simctl", "create", "ProxyCat CI", "pro", self.runtime], text=True
        )

    @patch("builtins.print")
    @patch("tools.ci_simulator.subprocess.run")
    @patch("tools.ci_simulator.inventory")
    def test_refreshes_inventory_after_downloading_runtime(self, inventory, download, output):
        inventory.side_effect = [{"runtimes": []}, self.listing]
        ci_simulator.main()
        download.assert_called_once()
        output.assert_called_once_with("SIMULATOR_UDID=B")

    def test_shared_simulator_discovery_sorts_runtimes_numerically(self):
        listing = {
            "devices": {
                "com.apple.CoreSimulator.SimRuntime.iOS-26-2": [
                    {"name": "iPhone 17 Pro", "udid": "IOS-26-2", "isAvailable": True},
                ],
                "com.apple.CoreSimulator.SimRuntime.iOS-26-10": [
                    {"name": "iPhone 17 Pro", "udid": "IOS-26-10", "isAvailable": True},
                ],
                "com.apple.CoreSimulator.SimRuntime.iOS-18-5": [
                    {"name": "iPhone 17 Pro", "udid": "IOS-18-5", "isAvailable": True},
                ],
            }
        }
        devices = simulators.ios_devices(listing)
        self.assertEqual([d.udid for d in devices], ["IOS-26-10", "IOS-26-2", "IOS-18-5"])
        self.assertEqual([d.os for d in devices], ["iOS 26.10", "iOS 26.2", "iOS 18.5"])
        self.assertEqual(simulators.find_udid("iPhone 17 Pro", listing), "IOS-26-10")
        self.assertEqual(simulators.find_udid("IOS-18-5", listing), "IOS-18-5")
        with self.assertRaisesRegex(BuildError, "no available simulator"):
            simulators.find_udid("missing", listing)


class SnapshotScriptTests(unittest.TestCase):
    def _write_executable(self, path: Path, body: str) -> None:
        path.write_text(body, encoding="utf-8")
        path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)

    def test_snapshots_script_filters_to_ios_and_picks_highest_numeric_runtime(self):
        listing = {
            "devices": {
                "com.apple.CoreSimulator.SimRuntime.watchOS-26-10": [
                    {"name": "iPhone 17 Pro", "udid": "WATCH-UDID", "isAvailable": True},
                ],
                "com.apple.CoreSimulator.SimRuntime.iOS-27-0": [
                    {"name": "iPhone 17 Pro", "udid": "UNAVAILABLE-UDID", "isAvailable": False},
                ],
                "com.apple.CoreSimulator.SimRuntime.iOS-18-5": [
                    {"name": "iPhone 17 Pro", "udid": "IOS-18-5", "isAvailable": True},
                ],
                "com.apple.CoreSimulator.SimRuntime.iOS-26-2": [
                    {"name": "iPhone 17 Pro", "udid": "IOS-26-2", "isAvailable": True},
                ],
                "com.apple.CoreSimulator.SimRuntime.iOS-26-10": [
                    {"name": "iPhone 17 Pro", "udid": "IOS-26-10", "isAvailable": True},
                ],
                "com.apple.CoreSimulator.SimRuntime.iOS-26-5": [
                    {"name": "iPhone 17 Pro", "udid": "IOS-26-5", "isAvailable": True},
                ],
            }
        }
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            bin_dir = root / "bin"
            bin_dir.mkdir()
            inventory_path = root / "simctl.json"
            inventory_path.write_text(json.dumps(listing), encoding="utf-8")
            log_path = root / "xcodebuild.log"

            self._write_executable(
                bin_dir / "xcrun",
                f"#!/bin/sh\ncat '{inventory_path}'\n",
            )
            self._write_executable(
                bin_dir / "xcodebuild",
                f"#!/bin/sh\nprintf '%s\\n' \"$*\" >> '{log_path}'\n",
            )
            env = dict(os.environ, PATH=f"{bin_dir}{os.pathsep}{os.environ.get('PATH', '')}")

            result = subprocess.run(
                ["/bin/sh", str(ROOT / "tools/snapshots.sh"), "iPhone 17 Pro"],
                cwd=ROOT,
                env=env,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            invocations = log_path.read_text(encoding="utf-8").splitlines()
            self.assertEqual(len(invocations), 5)
            for line in invocations:
                self.assertIn("-destination platform=iOS Simulator,id=IOS-26-10", line)

            missing = subprocess.run(
                ["/bin/sh", str(ROOT / "tools/snapshots.sh"), "WATCH-UDID"],
                cwd=ROOT,
                env=env,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertNotEqual(missing.returncode, 0)
            self.assertIn("no available simulator named 'WATCH-UDID'", missing.stderr)
