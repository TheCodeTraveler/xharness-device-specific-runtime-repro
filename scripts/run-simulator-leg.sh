#!/usr/bin/env bash
# Usage: scripts/run-simulator-leg.sh setup|run simulator-bug|simulator-control
# setup: picks the runtime, creates and boots the simulator (a failure here is a runner problem, not a repro result).
# run:   runs the real `xharness apple test` on that simulator and asserts the leg.
set -uo pipefail

mode="$1"
leg="$2"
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

run_time_boxed() {
  local seconds="$1"; shift
  perl -e 'alarm shift; exec @ARGV' "$seconds" "$@"
}

# simctl bootstatus -b exits 0 even when the boot ends in "Data Migration Failed", so read the last status line.
boot_and_check() {
  xcrun simctl bootstatus "$1" -b > "$2" 2>&1
  tail -n 3 "$2" | grep -q "Finished" && ! tail -n 3 "$2" | grep -q "Failed"
}

setup_simulator() {
  xcrun simctl list runtimes -j > "$result_dir/runtimes.json"
  xcrun simctl list runtimes > "$result_dir/runtimes.txt"

  # A device-specific runtime has a suffix after the version, such as iOS-27-2-iPhone19-4.
  local device_specific_runtime general_runtime runtime device_type bug_device_type
  device_specific_runtime=$(jq -r --arg p "$runtime_prefix" '[.runtimes[] | select(.isAvailable and (.identifier | test("^" + $p + "iOS-[0-9]+-[0-9]+-[A-Za-z]")))][0].identifier // empty' "$result_dir/runtimes.json")
  [ -n "$device_specific_runtime" ] || fail "Setup: this runner has no available device-specific iOS simulator runtime (see runtimes.txt)."
  general_runtime=$(echo "$device_specific_runtime" | sed -E 's/^(.*iOS-[0-9]+-[0-9]+)-[A-Za-z].*$/\1/')
  jq -e --arg id "$general_runtime" '.runtimes[] | select(.isAvailable and .identifier == $id)' "$result_dir/runtimes.json" > /dev/null \
    || fail "Setup: this runner has no general runtime $general_runtime next to $device_specific_runtime."

  # Both legs use the device type the bug leg gets, so only the runtime differs; the fallback is for a general runtime that does not list it.
  bug_device_type=$(jq -r --arg id "$device_specific_runtime" '[.runtimes[] | select(.identifier == $id) | .supportedDeviceTypes[] | select(.identifier | test("iPhone"))][0].identifier // empty' "$result_dir/runtimes.json")
  [ -n "$bug_device_type" ] || fail "Setup: runtime $device_specific_runtime lists no iPhone device type."

  if [ "$leg" = "simulator-bug" ]; then
    runtime="$device_specific_runtime"
    device_type="$bug_device_type"
  else
    runtime="$general_runtime"
    device_type=$(jq -r --arg id "$runtime" --arg t "$bug_device_type" '[.runtimes[] | select(.identifier == $id) | .supportedDeviceTypes[] | select(.identifier == $t)][0].identifier // empty' "$result_dir/runtimes.json")
    if [ -z "$device_type" ]; then
      device_type=$(jq -r --arg id "$runtime" '[.runtimes[] | select(.identifier == $id) | .supportedDeviceTypes[] | select(.identifier | test("iPhone") and (test("Duo") | not))][0].identifier // empty' "$result_dir/runtimes.json")
      echo "Device type fallback: $runtime does not support $bug_device_type, using $device_type"
    fi
  fi
  [ -n "$device_type" ] || fail "Setup: runtime $runtime lists no usable device type."

  local udid final_boot_status app_for_check
  app_for_check=$(find "$repo_root/ReproApp/bin" -name 'ReproApp.app' -type d | head -1)
  [ -n "$app_for_check" ] || fail "Setup: the ReproApp.app bundle was not built."
  udid=$(xcrun simctl create "repro-$leg" "$device_type" "$runtime") || fail "Setup: simctl create failed for $device_type on $runtime."
  boot_and_check "$udid" "$result_dir/bootstatus.log" || {
    echo "First boot of $udid did not finish ($(grep -v "^\$" "$result_dir/bootstatus.log" | tail -n 1)); erasing and booting once more."
    xcrun simctl shutdown "$udid" > /dev/null 2>&1
    xcrun simctl erase "$udid" || fail "Setup: simctl erase failed for $udid."
    boot_and_check "$udid" "$result_dir/bootstatus-retry.log" || fail "Setup: the simulator $udid did not finish booting after an erase and retry (see bootstatus-retry.log)."
    cp "$result_dir/bootstatus-retry.log" "$result_dir/bootstatus.log.final"
  }
  [ -f "$result_dir/bootstatus-retry.log" ] && final_boot_status=$(grep -v "^\$" "$result_dir/bootstatus-retry.log" | tail -n 1) || final_boot_status=$(grep -v "^\$" "$result_dir/bootstatus.log" | tail -n 1)

  # A freshly booted hosted-runner simulator needs minutes for its first install; a simulator that cannot install even then is broken and must fail setup, not show up as a repro result.
  run_time_boxed 600 xcrun simctl install "$udid" "$app_for_check" > "$result_dir/preflight-install.log" 2>&1 \
    || fail "Setup: simctl install of the app failed on $udid (see preflight-install.log)."
  run_time_boxed 300 xcrun simctl uninstall "$udid" com.companyname.ReproApp >> "$result_dir/preflight-install.log" 2>&1 \
    || fail "Setup: simctl uninstall of the app failed on $udid (see preflight-install.log)."
  echo "Simulator $udid: $device_type on $runtime"
  echo "runtime=$runtime deviceType=$device_type bugDeviceType=$bug_device_type udid=$udid" > "$result_dir/simulator.txt"
  echo "finalBootStatus: $final_boot_status" >> "$result_dir/simulator.txt"
  echo "$udid" > "$result_dir/udid.txt"
}

run_leg() {
  [ -f "$result_dir/udid.txt" ] || fail "Setup: no simulator was set up for $leg."
  local udid runtime app xharness_exit os_version has_format_exception has_executing_marker
  udid=$(cat "$result_dir/udid.txt")
  runtime=$(sed -n 's/^runtime=\([^ ]*\) .*/\1/p' "$result_dir/simulator.txt")

  app=$(find "$repo_root/ReproApp/bin" -name 'ReproApp.app' -type d | head -1)
  [ -n "$app" ] || fail "Setup: the ReproApp.app bundle was not built."

  "$repo_root/tools/xharness" apple test --app "$app" --target ios-simulator-64 --device "$udid" \
    --timeout 00:05:00 --launch-timeout 00:05:00 --verbosity=Debug -o "$result_dir/xharness" 2>&1 | tee "$console_log"
  xharness_exit=${PIPESTATUS[0]}
  echo "xharness exit code: $xharness_exit" | tee -a "$result_dir/simulator.txt"

  grep -q "was installed successfully" "$console_log" || fail "Run: xharness did not install the app, so the leg did not exercise the bug path (exit $xharness_exit)."
  os_version=$(sed -n 's/.*"deviceOsVersion": "\([^"]*\)".*/\1/p' "$console_log" | head -1)
  [ -n "$os_version" ] || fail "Run: xharness wrote no deviceOsVersion (exit $xharness_exit)."

  has_format_exception=false
  grep -q "System.FormatException: Simulator OS version is not in the expected format." "$console_log" && has_format_exception=true
  has_executing_marker=false
  grep -q "Executing 'ReproApp' on ios-simulator-64" "$console_log" && has_executing_marker=true

  if [ "$leg" = "simulator-bug" ]; then
    [ "$has_format_exception" = true ] || fail "Bug not shown: no FormatException in the xharness log (deviceOsVersion $os_version, exit $xharness_exit)."
    grep -q "ResultFileHandler.IsVersionSupported" "$console_log" || fail "Bug not shown: the FormatException did not come from ResultFileHandler.IsVersionSupported."
    [ "$xharness_exit" -eq 71 ] || fail "Bug not shown: expected exit code 71, got $xharness_exit."
    [ "$has_executing_marker" = false ] || fail "Bug not shown: xharness got past the version check and started the app."
    echo "$os_version" | grep -Eq '^[0-9]+\.[0-9]+\.[A-Za-z]' || fail "Bug not shown: deviceOsVersion '$os_version' has no device suffix."
    pass "xharness exit $xharness_exit, FormatException from ResultFileHandler.IsVersionSupported, app installed and never launched, deviceOsVersion '$os_version' on $runtime ($(sed -n 's/.*deviceType=\([^ ]*\) .*/\1/p' "$result_dir/simulator.txt"))"
  else
    [ "$has_format_exception" = false ] || fail "Control not clean: FormatException on the general runtime $runtime."
    [ "$has_executing_marker" = true ] || fail "Control did not pass the version check and start the app: no \"Executing 'ReproApp'\" line (exit $xharness_exit)."
    echo "$os_version" | grep -Eq '^[0-9]+\.[0-9]+$' || fail "Control not clean: deviceOsVersion '$os_version' is not a plain version."
    pass "no FormatException, xharness passed the version check and started the app (exit $xharness_exit; the empty app is not a test runner, so a non-zero exit is expected), deviceOsVersion '$os_version' on $runtime ($(sed -n 's/.*deviceType=\([^ ]*\) .*/\1/p' "$result_dir/simulator.txt"))"
  fi
}

case "$mode" in
  setup) setup_simulator ;;
  run) run_leg ;;
  *) echo "Usage: $0 setup|run simulator-bug|simulator-control"; exit 2 ;;
esac
