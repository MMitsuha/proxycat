import unittest
from unittest.mock import patch

from tools import ci_simulator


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
