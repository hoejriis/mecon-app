#!/bin/sh
# Runs PushFlowTests: the app in a simulator and a synthetic in-app Backend. While the app is
# in the background, this script sends visible.apns with `simctl push` and hands refresh.apns
# to the app, which gives it to its own delegate (`simctl push` does not reach that handler).
#
# Usage: scripts/push_flow.sh
#
# It runs in the host's one simulator slot (scripts/sim_slot.py), waiting while another holds it.
#
#   PUSH_FLOW_SIM            UDID of a simulator to use; without it one is made and deleted
#   PUSH_FLOW_OUT            output folder (default: a new folder under $TMPDIR)
#   PUSH_FLOW_DERIVED_DATA   Xcode derived data (default: .derivedData)
#   PUSH_FLOW_PACKAGES       Xcode source packages (default: inside the derived data)
#   PUSH_FLOW_TIMEOUT        seconds allowed for the build and the flow (default: 1800)
#
# Prints the output folder, which holds xcodebuild.log and push-log.txt (the app's push lines).
# The test and this script take turns through files in that folder.
set -eu
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/.." && pwd)"
# Starts itself again inside the slot: everything below uses a simulator.
if [ "${1:-}" != "--in-slot" ]; then
  exec python3 "$here/sim_slot.py" --label "${MC1_SIM_SLOT_LABEL:-push_flow}" -- "$here/push_flow.sh" --in-slot
fi
bundle="io.github.hoejriis.mecon.dev"
timeout="${PUSH_FLOW_TIMEOUT:-1800}"

out="${PUSH_FLOW_OUT:-${TMPDIR:-/tmp}/mecon-push-flow/$(date +%Y%m%d-%H%M%S)-$$}"
mkdir -p "$out"
out="$(cd "$out" && pwd)"
rm -f "$out/ready" "$out/new-message" "$out/served" "$out/pushed" "$out/deliver.apns" "$out/push-log.txt" "$out/xcodebuild.log"

sim="${PUSH_FLOW_SIM:-}"
made_sim=""
runner=""
# shellcheck disable=SC2329 # run by the trap below
cleanup() {
  if [ -n "$runner" ] && kill "$runner" 2>/dev/null; then
    # The slot is released when this script exits: wait for xcodebuild to end first, at most 60 s.
    tries=0
    while kill -0 "$runner" 2>/dev/null && [ "$tries" -lt 60 ]; do
      tries=$((tries + 1))
      sleep 1
    done
  fi
  [ -z "$made_sim" ] || xcrun simctl delete "$made_sim" >/dev/null 2>&1 || true
}
trap cleanup EXIT
trap 'exit 130' INT TERM

if [ -z "$sim" ]; then
  made_sim="$(xcrun simctl create "mecon-push-$$" "iPhone 17e")"
  sim="$made_sim"
fi
xcrun simctl bootstatus "$sim" -b >/dev/null
# XCUITest reads the app through accessibility, which a new simulator has off.
for key in AccessibilityEnabled ApplicationAccessibilityEnabled; do
  xcrun simctl spawn "$sim" defaults write com.apple.Accessibility "$key" -bool true
done
# A fresh install, so the log holds this run only.
xcrun simctl uninstall "$sim" "$bundle" >/dev/null 2>&1 || true

# What `make generate` does, without needing GNU Make 3.82+.
[ -f "$repo/dev.yml" ] || printf 'settings:\n  base:\n    DEVELOPMENT_TEAM: ""\n' >"$repo/dev.yml"
(cd "$repo" && { mkdir -p MC1/Resources/Generated && swiftgen config run --config swiftgen.yml && xcodegen generate; } >"$out/xcodebuild.log" 2>&1) || {
  echo "could not generate the Xcode project; see $out/xcodebuild.log" >&2
  exit 1
}

set -- -project "$repo/MC1.xcodeproj" -scheme MC1Screenshots \
  -destination "platform=iOS Simulator,id=$sim" \
  -derivedDataPath "${PUSH_FLOW_DERIVED_DATA:-$repo/.derivedData}"
[ -z "${PUSH_FLOW_PACKAGES:-}" ] || set -- "$@" -clonedSourcePackagesDirPath "$PUSH_FLOW_PACKAGES"
TEST_RUNNER_PUSH_FLOW_DIR="$out" perl -e 'alarm shift; exec @ARGV' "$timeout" \
  xcodebuild test "$@" -only-testing:MC1ScreenshotUITests/PushFlowTests \
  -parallel-testing-enabled NO -collect-test-diagnostics never \
  >>"$out/xcodebuild.log" 2>&1 &
runner=$!

# The app's push lines, from the debug log in its store.
push_lines() {
  data="$(xcrun simctl get_app_container "$sim" "$bundle" data 2>/dev/null || true)"
  [ -n "$data" ] || return 0
  group="$(xcrun simctl get_app_container "$sim" "$bundle" groups 2>/dev/null | cut -f2 | head -n 1)"
  store=""
  [ -z "$group" ] || store="$(find "$group" -name default.store 2>/dev/null | head -n 1)"
  [ -n "$store" ] || store="$(find "$data" -name default.store 2>/dev/null | head -n 1)"
  [ -n "$store" ] || return 0
  sqlite3 -separator ' ' "$store" "select ZCATEGORY || ':', ZMESSAGE from ZDEBUGLOGENTRY
    where ZCATEGORY in ('NativePush', 'PushAppDelegate') or ZMESSAGE like 'push %'
    order by ZTIMESTAMP" 2>/dev/null || true
}

# Waits while the test runs: for a file (`ready`), then for the handler's outcome line.
while [ ! -f "$out/ready" ] && kill -0 "$runner" 2>/dev/null; do
  sleep 1
done
if [ -f "$out/ready" ]; then
  # The Backend has one more message; the push says where.
  : >"$out/new-message"
  PUSH_SIM="$sim" "$here/push_sim.sh" "$bundle" "$repo/MC1Tests/Fixtures/push/visible.apns"
  # Written whole, then renamed: the app reads it as soon as it appears.
  cp "$repo/MC1Tests/Fixtures/push/refresh.apns" "$out/deliver.tmp"
  mv "$out/deliver.tmp" "$out/deliver.apns"
  tries=0
  while [ "$tries" -lt 60 ] && ! push_lines | grep -q "push fetch result="; do
    tries=$((tries + 1))
    sleep 1
  done
  # The test brings the app back only after `pushed`, so a message served by now was read in the background.
  if [ -f "$out/served" ]; then : >"$out/served-in-background"; fi
  # Written whole, then renamed: the test reads it as soon as it appears.
  push_lines >"$out/pushed.tmp"
  cp "$out/pushed.tmp" "$out/push-log.txt"
  mv "$out/pushed.tmp" "$out/pushed"
fi

status=0
wait "$runner" || status=$?
runner=""
if [ ! -f "$out/served" ]; then
  echo "the app never read the pushed message" >&2
  [ "$status" -ne 0 ] || status=1
elif [ ! -f "$out/served-in-background" ]; then
  echo "the app read the pushed message only after it came back to the foreground" >&2
  [ "$status" -ne 0 ] || status=1
fi
# A skipped test also exits 0.
if ! grep -q "Test Case .*testPushRefreshesTheConversation.* passed" "$out/xcodebuild.log"; then
  echo "PushFlowTests did not pass" >&2
  [ "$status" -ne 0 ] || status=1
fi
# The Debug entitlement is what gets a token: without it the flow would still pass, so the line is required.
if ! grep -q "push registered with the Backend" "$out/push-log.txt" 2>/dev/null; then
  echo "the app never registered for push (Debug aps-environment?)" >&2
  [ "$status" -ne 0 ] || status=1
fi
if [ -f "$out/push-log.txt" ]; then cat "$out/push-log.txt"; fi
[ "$status" -eq 0 ] || grep -E "error:|Test Case .* failed|BUILD FAILED|TEST FAILED" "$out/xcodebuild.log" | tail -n 30 >&2 || true
echo "$out"
exit "$status"
