#!/bin/bash
# usage: ui_tests.sh NAME XCTESTRUN -only-testing:... ; runs on the simulator in $RUNNER_TEMP/device_id
# and writes $RUNNER_TEMP/NAME.xcresult. env: as for boot_simulator.sh.
# Retries once, and only when the UI test runner never started. No test ran, so no result is replaced.
set -uo pipefail
name="$1" plan="$2"
shift 2
for attempt in 1 2; do
  device="$(cat "$RUNNER_TEMP/device_id")"
  log="$RUNNER_TEMP/$name.log"
  rm -rf "$RUNNER_TEMP/$name.xcresult"
  code=0
  xcodebuild test-without-building -xctestrun "$plan" \
    -destination "platform=iOS Simulator,id=$device" -parallel-testing-enabled NO \
    "$@" -resultBundlePath "$RUNNER_TEMP/$name.xcresult" \
    -testLanguage en -testRegion US \
    -test-timeouts-enabled YES -maximum-test-execution-time-allowance 120 2>&1 | tee "$log" || code=1
  if [ "$attempt" = 1 ] && [ "$code" != 0 ] && grep -q "failed to initialize for UI testing" "$log" \
     && ! grep -q "^Test Case " "$log"; then
    echo "::warning::UI test runner did not start; retrying once on a new simulator"
    cp "$log" "$RUNNER_TEMP/$name-init.log" || echo "::warning::Could not preserve the first attempt log"
    xcrun simctl shutdown "$device" || true
    bash "$(dirname "$0")/boot_simulator.sh" || break
    continue
  fi
  break
done
exit "$code"
