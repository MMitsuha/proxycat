#!/bin/sh
# Runs SnapshotTests once per shipped language.
#
# Usage:
#   tools/snapshots.sh [device name or UDID]          # compare goldens
#   PROXYCAT_UPDATE_SNAPSHOTS=1 tools/snapshots.sh    # re-record goldens
#
# The device defaults to "iPhone 17 Pro"; derived data defaults to
# build/ci-snapshots (override with PROXYCAT_SNAPSHOT_DERIVED_DATA to
# reuse an existing build, e.g. build/ci-ui from the UI-tests job).
set -eu

DEVICE_NAME="${1:-iPhone 17 Pro}"
DERIVED_DATA="${PROXYCAT_SNAPSHOT_DERIVED_DATA:-build/ci-snapshots}"
LANGUAGES="en zh-Hans ja ru ar"
UDID=$(
    python3 - "$DEVICE_NAME" <<'EOF'
import json
import subprocess
import sys

name = sys.argv[1]
listing = subprocess.run(
    ["xcrun", "simctl", "list", "devices", "available", "-j"],
    capture_output=True, text=True, check=True,
)
devices_by_runtime = json.loads(listing.stdout)["devices"]


def runtime_version(runtime):
    return tuple(int(part) for part in runtime.split(".iOS-", 1)[-1].split("-") if part.isdigit())


ios_runtimes = sorted(
    (runtime for runtime in devices_by_runtime if ".iOS-" in runtime),
    key=runtime_version,
    reverse=True,
)
for runtime in ios_runtimes:
    for device in devices_by_runtime[runtime]:
        if device.get("isAvailable", True) and name in (device["name"], device["udid"]):
            print(device["udid"])
            raise SystemExit(0)
sys.exit(f"no available simulator named {name!r}")
EOF
)

for language in $LANGUAGES; do
    echo "==> ProxyCat snapshots: $language ($DEVICE_NAME)"
    TEST_RUNNER_PROXYCAT_SNAPSHOT_LANGUAGE="$language" \
    TEST_RUNNER_PROXYCAT_UPDATE_SNAPSHOTS="${PROXYCAT_UPDATE_SNAPSHOTS:-0}" \
    TEST_RUNNER_TZ=Asia/Shanghai \
    xcodebuild test \
        -project ProxyCat.xcodeproj \
        -scheme SnapshotTests \
        -destination "platform=iOS Simulator,id=$UDID" \
        -testLanguage "$language" -testRegion US \
        -derivedDataPath "$DERIVED_DATA" \
        -parallel-testing-enabled NO \
        CODE_SIGNING_ALLOWED=NO
done
