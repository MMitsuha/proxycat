"""Shared iOS Simulator discovery and runtime version sorting."""

from __future__ import annotations

import json
import re
import subprocess
import sys
from collections.abc import Mapping
from dataclasses import dataclass

from .config import BuildError


@dataclass(frozen=True, slots=True)
class Simulator:
    udid: str
    name: str
    os: str
    state: str
    runtime: str
    device_type: str | None = None

    def as_device(self) -> dict[str, str]:
        return {
            "platform": "sim",
            "udid": self.udid,
            "name": self.name,
            "os": self.os,
            "state": self.state,
        }


def parse_version(value: str) -> tuple[int, ...]:
    """Parse a dot- or dash-separated numeric version string for ordering."""
    return tuple(int(part) for part in re.split(r"[.-]", value) if part.isdigit())


def runtime_version(identifier: str) -> tuple[int, ...]:
    return parse_version(identifier.split(".iOS-", 1)[-1])


def runtime_os(identifier: str) -> str:
    return "iOS " + identifier.split(".iOS-", 1)[-1].replace("-", ".")


def ios_runtimes(listing: Mapping[str, object], *, version: str | None = None) -> list[dict]:
    """Return available iOS runtimes from simctl JSON, newest numeric version first."""
    try:
        runtimes = listing.get("runtimes", [])
        if not isinstance(runtimes, list):
            raise TypeError("runtimes must be a list")
        return sorted(
            (
                runtime
                for runtime in runtimes
                if runtime.get("isAvailable")
                and ".iOS-" in runtime.get("identifier", "")
                and (not version or runtime.get("version") == version)
            ),
            key=lambda runtime: parse_version(str(runtime["version"])),
            reverse=True,
        )
    except (ValueError, KeyError, TypeError, AttributeError) as error:
        raise BuildError(f"invalid simctl runtime list: {error}") from error


def ios_devices(listing: Mapping[str, object]) -> list[Simulator]:
    """Return available iOS simulators from simctl JSON, newest numeric runtime first."""
    try:
        devices_by_runtime = listing["devices"]
        if not isinstance(devices_by_runtime, dict):
            raise TypeError("devices must be an object")
        runtimes = sorted(
            (runtime for runtime in devices_by_runtime if ".iOS-" in runtime),
            key=runtime_version,
            reverse=True,
        )
        result = []
        for runtime in runtimes:
            os_label = runtime_os(runtime)
            for item in devices_by_runtime[runtime]:
                if not item.get("isAvailable", True):
                    continue
                result.append(
                    Simulator(
                        udid=item["udid"],
                        name=item.get("name", ""),
                        os=os_label,
                        state=item.get("state", "Shutdown"),
                        runtime=runtime,
                        device_type=item.get("deviceTypeIdentifier"),
                    )
                )
        return result
    except (ValueError, KeyError, TypeError, AttributeError) as error:
        raise BuildError(f"invalid simctl device list: {error}") from error


def parse_devices(raw: str) -> list[Simulator]:
    try:
        listing = json.loads(raw)
    except ValueError as error:
        raise BuildError(f"invalid simctl device list: {error}") from error
    if not isinstance(listing, Mapping):
        raise BuildError("invalid simctl device list: expected JSON object")
    return ios_devices(listing)


def load_inventory(*, available_devices_only: bool = False) -> dict:
    command = ["xcrun", "simctl", "list"]
    if available_devices_only:
        command.extend(["devices", "available"])
    command.append("-j")
    try:
        output = subprocess.check_output(command, text=True)
        listing = json.loads(output)
    except (OSError, subprocess.CalledProcessError, ValueError) as error:
        raise BuildError(f"invalid simctl device list: {error}") from error
    if not isinstance(listing, dict):
        raise BuildError("invalid simctl device list: expected JSON object")
    return listing


def find_udid(selector: str, listing: Mapping[str, object] | None = None) -> str:
    """Resolve a simulator name or UDID, preferring the highest numeric iOS runtime."""
    data = load_inventory(available_devices_only=True) if listing is None else listing
    for device in ios_devices(data):
        if selector in (device.name, device.udid):
            return device.udid
    raise BuildError(f"no available simulator named {selector!r}")


def main(argv: list[str] | None = None) -> int:
    args = sys.argv[1:] if argv is None else argv
    if len(args) != 2 or args[0] != "resolve":
        print("usage: python3 -m tools.proxycat_build.simulators resolve <name-or-udid>", file=sys.stderr)
        return 2
    try:
        print(find_udid(args[1]))
    except BuildError as error:
        print(error, file=sys.stderr)
        return error.exit_code
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
