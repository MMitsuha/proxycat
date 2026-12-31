"""Select an iPhone for GitHub Actions, provisioning one on empty runners."""

from __future__ import annotations

import argparse
import subprocess
import sys
from pathlib import Path

if __package__ in (None, ""):
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from tools.proxycat_build import simulators


def inventory():
    return simulators.load_inventory()


def select_iphone(listing, version=None):
    runtimes = simulators.ios_runtimes(listing, version=version)
    # Prefer the snapshot baseline model, then other iPhones on the newest runtime.
    phones = [
        (runtime["identifier"], model)
        for runtime in runtimes
        for model in runtime["supportedDeviceTypes"]
        if model["productFamily"] == "iPhone"
    ]
    phones.sort(key=lambda pair: pair[1]["name"] != "iPhone 17 Pro")
    if not phones:
        return None
    available = simulators.ios_devices(listing)
    for runtime, model in phones:
        for device in available:
            if device.runtime == runtime and device.device_type == model["identifier"]:
                return device.udid
    runtime, model = phones[0]
    return subprocess.check_output(
        ["xcrun", "simctl", "create", "ProxyCat CI", model["identifier"], runtime],
        text=True,
    ).strip()


def main(version=None):
    udid = select_iphone(inventory(), version)
    if not udid:
        command = ["xcodebuild", "-downloadPlatform", "iOS"]
        if version:
            command.extend(["-buildVersion", version])
        subprocess.run(command, check=True, stdout=sys.stderr)
        udid = select_iphone(inventory(), version)
    if not udid:
        sys.exit("No available iOS runtime supports an iPhone")
    print(f"SIMULATOR_UDID={udid}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--runtime", help="Require a specific iOS version for UI tests")
    main(parser.parse_args().runtime)
