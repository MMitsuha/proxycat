#!/bin/sh
# Runs SnapshotTests once per shipped language.
#
# The snapshot host app resolves localized strings at launch, and neither
# runtime AppleLanguages writes nor environment locales move that; the
# launch language comes from the app's own defaults domain. Every locale
# therefore gets its own xcodebuild run with that domain preset first.
# The tests skip every locale that does not match the launch language,
# so each run produces (or checks) exactly one column of goldens.
#
# Usage:
#   tools/snapshots.sh [device name]                  # compare goldens
#   PROXYCAT_UPDATE_SNAPSHOTS=1 tools/snapshots.sh    # re-record goldens
#
# The device defaults to "iPhone 17 Pro"; derived data defaults to
# build/ci-snapshots (override with PROXYCAT_SNAPSHOT_DERIVED_DATA to
# reuse an existing build, e.g. build/ci-ui from the UI-tests job).
set -eu

DEVICE_NAME="${1:-iPhone 17 Pro}"
DERIVED_DATA="${PROXYCAT_SNAPSHOT_DERIVED_DATA:-build/ci-snapshots}"
LANGUAGES="en zh-Hans ja ru ar"
MARKER="Tests/SnapshotTests/.update-goldens"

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
for devices in json.loads(listing.stdout)["devices"].values():
    for device in devices:
        if device["name"] == name:
            print(device["udid"])
            raise SystemExit(0)
sys.exit(f"no available simulator named {name!r}")
EOF
)

if [ "${PROXYCAT_UPDATE_SNAPSHOTS:-}" = "1" ]; then
    # Simulator test processes do not inherit the calling shell's
    # environment; the harness reads this marker file instead.
    : >"$MARKER"
    trap 'rm -f "$MARKER"' EXIT
fi

for language in $LANGUAGES; do
    echo "==> ProxyCat snapshots: simulator language $language ($UDID)"
    xcrun simctl boot "$UDID" 2>/dev/null || true
    # The host app resolves its launch language from its own defaults
    # domain; writing the device's global domain does not move it. One
    # locale for formatting across every run, so goldens never depend on
    # the device's regional settings either.
    xcrun simctl spawn "$UDID" defaults write io.proxycat.Pcat AppleLanguages -array "$language"
    xcrun simctl spawn "$UDID" defaults write io.proxycat.Pcat AppleLocale -string en_US
    xcodebuild test \
        -project ProxyCat.xcodeproj \
        -scheme SnapshotTests \
        -destination "platform=iOS Simulator,id=$UDID" \
        -derivedDataPath "$DERIVED_DATA" \
        -parallel-testing-enabled NO \
        CODE_SIGNING_ALLOWED=NO
done
