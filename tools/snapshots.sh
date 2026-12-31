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

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
REPO_ROOT=$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)
DEVICE_NAME="${1:-iPhone 17 Pro}"
DERIVED_DATA="${PROXYCAT_SNAPSHOT_DERIVED_DATA:-build/ci-snapshots}"
LANGUAGES="en zh-Hans ja ru ar"
UDID=$(PYTHONPATH="$REPO_ROOT${PYTHONPATH:+:$PYTHONPATH}" python3 -m tools.proxycat_build.simulators resolve "$DEVICE_NAME")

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
