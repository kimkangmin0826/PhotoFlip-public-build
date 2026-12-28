#!/bin/bash
# Self-check of the retry rule with stand-in xcodebuild and xcrun.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"
printf '#!/bin/sh\n[ "$2" = create ] && echo new-device\nexit 0\n' > "$tmp/xcrun"
cat > "$tmp/xcodebuild" <<'STUB'
#!/bin/sh
n=$(($(cat "$RUNNER_TEMP/n" 2>/dev/null || echo 0) + 1)); echo "$n" > "$RUNNER_TEMP/n"
case "$SCENARIO:$n" in
  pass:*) echo "Test Case 'a' passed"; exit 0 ;;
  fail:*) echo "Test Case 'a' failed"; exit 65 ;;
  init_then_pass:1|init_always:*) echo "The test runner failed to initialize for UI testing."; exit 65 ;;
  init_then_pass:*) echo "Test Case 'a' passed"; exit 0 ;;
  init_after_tests:*) printf "Test Case 'a' failed\nfailed to initialize for UI testing\n"; exit 65 ;;
esac
STUB
chmod +x "$tmp/xcrun" "$tmp/xcodebuild"
check() {  # scenario expected_exit expected_runs expected_device
  rm -f "$tmp/n"
  echo first-device > "$tmp/device_id"
  got=0
  SCENARIO="$1" RUNNER_TEMP="$tmp" DEVICE_TYPE=t RUNTIME=r PATH="$tmp:$PATH" \
    bash "$here/ui_tests.sh" t plan >/dev/null 2>&1 || got=1
  actual="$got $(cat "$tmp/n") $(cat "$tmp/device_id")"
  [ "$actual" = "$2 $3 $4" ] || { echo "$1: got $actual, expected $2 $3 $4"; exit 1; }
  if [ "$3" = 2 ]; then
    grep -q "failed to initialize for UI testing" "$tmp/t-init.log"
    rm -f "$tmp/t-init.log"
  fi
}
check pass 0 1 first-device
check fail 1 1 first-device
check init_then_pass 0 2 new-device
check init_always 1 2 new-device
check init_after_tests 1 1 first-device
echo ok
