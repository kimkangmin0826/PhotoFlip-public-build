#!/bin/bash
# Creates a fresh simulator, waits for it to finish booting and records its id in $RUNNER_TEMP/device_id.
# env: DEVICE_TYPE, RUNTIME, optional SEED_DIR (photos to add).
# A new device is used because a UI runner that cannot start stays broken for the life of that boot.
set -euo pipefail
device="$(xcrun simctl create "ci-$(date +%s)-$$" "$DEVICE_TYPE" "$RUNTIME")"
xcrun simctl boot "$device"
xcrun simctl bootstatus "$device" -b
if [ -n "${SEED_DIR:-}" ]; then
  xcrun simctl addmedia "$device" "$SEED_DIR"/*.png
fi
echo "$device" > "$RUNNER_TEMP/device_id"
