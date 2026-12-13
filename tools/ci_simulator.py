"""Select an iPhone for GitHub Actions, provisioning one on empty runners."""

import argparse
import json
import subprocess
import sys


def inventory():
    return json.loads(subprocess.check_output(["xcrun", "simctl", "list", "-j"]))


def select_iphone(listing, version=None):
    runtimes = sorted(
        (r for r in listing["runtimes"]
         if r["isAvailable"] and ".iOS-" in r["identifier"]
         and (not version or r["version"] == version)),
        key=lambda r: tuple(map(int, r["version"].split("."))),
        reverse=True,
    )
    # Prefer the snapshot baseline model, then other iPhones on the newest runtime.
    phones = [
        (runtime["identifier"], model)
        for runtime in runtimes
        for model in runtime["supportedDeviceTypes"]
        if model["productFamily"] == "iPhone"
    ]
    phones.sort(key=lambda pair: pair[1]["name"] != "iPhone 17 Pro")
    for runtime, model in phones:
        for device in listing["devices"].get(runtime, []):
            if device["isAvailable"] and device["deviceTypeIdentifier"] == model["identifier"]:
                return device["udid"]
    if phones:
        runtime, model = phones[0]
        return subprocess.check_output(
            ["xcrun", "simctl", "create", "ProxyCat CI", model["identifier"], runtime],
            text=True,
        ).strip()
    return None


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
