#!/usr/bin/env bash
# Usage: scripts/run-simulator-leg.sh simulator-bug|simulator-control
# Runs the real `xharness apple test` against a simulator on a device-specific (bug) or general (control) iOS runtime.
set -uo pipefail

leg="$1"
repo_root="$(cd "$(dirname "$0")/.." && pwd)"
result_dir="$repo_root/results/$leg"
mkdir -p "$result_dir"
console_log="$result_dir/xharness-console.log"
runtime_prefix="com.apple.CoreSimulator.SimRuntime."

fail() {
  echo "::error::$1"
  printf '{"leg":"%s","passed":false,"observed":"%s"}\n' "$leg" "$1" > "$result_dir/results.json"
  echo "$1" > "$result_dir/summary.txt"
  exit 1
}

pass() {
  echo "$1" | tee "$result_dir/summary.txt"
  printf '{"leg":"%s","passed":true,"observed":"%s"}\n' "$leg" "$1" > "$result_dir/results.json"
}

xcrun simctl list runtimes -j > "$result_dir/runtimes.json"
xcrun simctl list runtimes > "$result_dir/runtimes.txt"

# A device-specific runtime has a suffix after the version, such as iOS-27-2-iPhone19-4.
device_specific_runtime=$(jq -r --arg p "$runtime_prefix" '[.runtimes[] | select(.isAvailable and (.identifier | test("^" + $p + "iOS-[0-9]+-[0-9]+-[A-Za-z]")))][0].identifier // empty' "$result_dir/runtimes.json")
[ -n "$device_specific_runtime" ] || fail "Setup: this runner has no available device-specific iOS simulator runtime (see runtimes.txt)."
general_runtime=$(echo "$device_specific_runtime" | sed -E 's/^(.*iOS-[0-9]+-[0-9]+)-[A-Za-z].*$/\1/')
jq -e --arg id "$general_runtime" '.runtimes[] | select(.isAvailable and .identifier == $id)' "$result_dir/runtimes.json" > /dev/null \
  || fail "Setup: this runner has no general runtime $general_runtime next to $device_specific_runtime."

if [ "$leg" = "simulator-bug" ]; then
  runtime="$device_specific_runtime"
else
  runtime="$general_runtime"
fi

device_type=$(jq -r --arg id "$runtime" '[.runtimes[] | select(.identifier == $id) | .supportedDeviceTypes[] | select(.identifier | test("iPhone") and (test("Duo") | not))][0].identifier // empty' "$result_dir/runtimes.json")
if [ -z "$device_type" ]; then
  device_type=$(jq -r --arg id "$runtime" '[.runtimes[] | select(.identifier == $id) | .supportedDeviceTypes[]][0].identifier // empty' "$result_dir/runtimes.json")
fi
[ -n "$device_type" ] || fail "Setup: runtime $runtime lists no device type."

udid=$(xcrun simctl create "repro-$leg" "$device_type" "$runtime") || fail "Setup: simctl create failed for $device_type on $runtime."
echo "Simulator $udid: $device_type on $runtime"
echo "runtime=$runtime deviceType=$device_type udid=$udid" > "$result_dir/simulator.txt"

app=$(find "$repo_root/ReproApp/bin" -name 'ReproApp.app' -type d | head -1)
[ -n "$app" ] || fail "Setup: the ReproApp.app bundle was not built."

"$repo_root/tools/xharness" apple test --app "$app" --target ios-simulator-64 --device "$udid" \
  --timeout 00:01:30 --launch-timeout 00:01:00 -o "$result_dir/xharness" 2>&1 | tee "$console_log"
xharness_exit=${PIPESTATUS[0]}
echo "xharness exit code: $xharness_exit" | tee -a "$result_dir/simulator.txt"

grep -q "was installed successfully" "$console_log" || fail "Run: xharness did not install the app, so the leg did not exercise the bug path (exit $xharness_exit)."
os_version=$(sed -n 's/.*"deviceOsVersion": "\([^"]*\)".*/\1/p' "$console_log" | head -1)
[ -n "$os_version" ] || fail "Run: xharness wrote no deviceOsVersion (exit $xharness_exit)."

has_format_exception=false
grep -q "System.FormatException: Simulator OS version is not in the expected format." "$console_log" && has_format_exception=true

if [ "$leg" = "simulator-bug" ]; then
  [ "$has_format_exception" = true ] || fail "Bug not shown: no FormatException in the xharness log (deviceOsVersion $os_version, exit $xharness_exit)."
  grep -q "ResultFileHandler.IsVersionSupported" "$console_log" || fail "Bug not shown: the FormatException did not come from ResultFileHandler.IsVersionSupported."
  [ "$xharness_exit" -eq 71 ] || fail "Bug not shown: expected exit code 71, got $xharness_exit."
  echo "$os_version" | grep -Eq '^[0-9]+\.[0-9]+\.[A-Za-z]' || fail "Bug not shown: deviceOsVersion '$os_version' has no device suffix."
  pass "xharness exit 71, FormatException from ResultFileHandler.IsVersionSupported, deviceOsVersion '$os_version' on $runtime"
else
  [ "$has_format_exception" = false ] || fail "Control not clean: FormatException on the general runtime $runtime."
  grep -q "Starting test run for" "$console_log" || fail "Control did not reach the test run (exit $xharness_exit)."
  echo "$os_version" | grep -Eq '^[0-9]+\.[0-9]+$' || fail "Control not clean: deviceOsVersion '$os_version' is not a plain version."
  pass "no FormatException, xharness reached the test run (exit $xharness_exit, the empty app reports no results), deviceOsVersion '$os_version' on $runtime"
fi
