#!/bin/sh
# Runs one UI flow in a simulator against the journey test Backend and keeps what happened.
#
# Usage: scripts/observe.sh <flow>          flows: backend-signin
#
#   MECON_BACKEND_DIR      mecon-backend checkout (required; see ci/backend-journey/run.sh)
#   MECON_BACKEND_PYTHON   Python with that facade's dependencies (default: python3)
#   OBSERVE_SIM            UDID of a simulator to use; without it one is made and deleted
#   OBSERVE_OUT            output folder (default: a new folder under $TMPDIR)
#   OBSERVE_DERIVED_DATA   Xcode derived data (default: .derivedData)
#   JOURNEY_PORT           the test Backend's port (default: a free one)
#   OBSERVE_TIMEOUT        seconds allowed for the build and the flow (default: 1800)
#
# Prints the output folder, which holds:
#   persistent-log.txt   the app's debug log, from its store
#   store-summary.txt    row counts of every table in the SwiftData store
#   diagnostics.txt      the app's own "Export Debug Logs" file
#   screenshots/         one PNG per step of the flow
#   backend.log          the test Backend's log
# and xcodebuild.log. Exits non-zero when the flow failed or one of the five is missing.
# A Debug build only: the app takes the test Backend from its launch arguments.
set -eu
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/.." && pwd)"
bundle="io.github.hoejriis.mecon.dev"

flow="${1:-}"
case "$flow" in
  backend-signin) test="testBackendSignin" ;;
  *) echo "usage: scripts/observe.sh <flow>   (flows: backend-signin)" >&2; exit 2 ;;
esac
backend="${MECON_BACKEND_DIR:-}"
if [ ! -d "$backend/reader-backend/src" ]; then
  echo "set MECON_BACKEND_DIR to a mecon-backend checkout" >&2
  exit 2
fi
python="${MECON_BACKEND_PYTHON:-python3}"

out="${OBSERVE_OUT:-${TMPDIR:-/tmp}/mecon-observe/$flow-$(date +%Y%m%d-%H%M%S)-$$}"
mkdir -p "$out/screenshots"
out="$(cd "$out" && pwd)"
# A used folder must not pass off an earlier run's artefacts as this run's.
rm -f "$out/diagnostics.txt" "$out/persistent-log.txt" "$out/store-summary.txt" \
  "$out/backend.log" "$out/xcodebuild.log" "$out"/screenshots/*.png
# The app accepts the test Backend on a loopback address only: an inherited name must not move it.
unset JOURNEY_HOST

sim="${OBSERVE_SIM:-}"
made_sim=""
# shellcheck disable=SC2329 # run by the trap below
cleanup() {
  [ -z "$made_sim" ] || xcrun simctl delete "$made_sim" >/dev/null 2>&1 || true
}
trap cleanup EXIT
trap 'exit 130' INT TERM

if [ -z "$sim" ]; then
  made_sim="$(xcrun simctl create "mecon-observe-$$" "iPhone 17e")"
  sim="$made_sim"
fi
xcrun simctl bootstatus "$sim" -b >/dev/null
# XCUITest reads the app through accessibility, which a new simulator has off.
for key in AccessibilityEnabled ApplicationAccessibilityEnabled; do
  xcrun simctl spawn "$sim" defaults write com.apple.Accessibility "$key" -bool true
done
# A fresh install, so the store and the log hold this run only.
xcrun simctl uninstall "$sim" "$bundle" >/dev/null 2>&1 || true

# What `make generate` does, without needing GNU Make 3.82+.
[ -f "$repo/dev.yml" ] || printf 'settings:\n  base:\n    DEVELOPMENT_TEAM: ""\n' >"$repo/dev.yml"
(cd "$repo" && { mkdir -p MC1/Resources/Generated && swiftgen config run --config swiftgen.yml && xcodegen generate; } >"$out/xcodebuild.log" 2>&1) || {
  echo "could not generate the Xcode project; see $out/xcodebuild.log" >&2
  exit 1
}

# run.sh's default port may be taken, for instance by a journey in another checkout.
port="${JOURNEY_PORT:-$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')}"

status=0
JOURNEY_PORT="$port" JOURNEY_OUT="$out" TEST_RUNNER_OBSERVE_SCREENSHOTS="$out/screenshots" \
  "$repo/ci/backend-journey/run.sh" "$backend" "$python" -- \
  perl -e 'alarm shift; exec @ARGV' "${OBSERVE_TIMEOUT:-1800}" \
  xcodebuild test -project "$repo/MC1.xcodeproj" -scheme MC1Screenshots \
  -destination "platform=iOS Simulator,id=$sim" \
  -derivedDataPath "${OBSERVE_DERIVED_DATA:-$repo/.derivedData}" \
  -only-testing:"MC1ScreenshotUITests/ObserveFlowTests/$test" \
  -parallel-testing-enabled NO -collect-test-diagnostics never \
  >>"$out/xcodebuild.log" 2>&1 || status=$?

# The artefacts are collected after a failed flow too: that is when they are wanted. A step that
# fails here only warns, so the report below and the flow's exit status are never lost.
warn() {
  echo "warning: $*" >&2
}
xcrun simctl terminate "$sim" "$bundle" >/dev/null 2>&1 || true
data="$(xcrun simctl get_app_container "$sim" "$bundle" data 2>/dev/null || true)"
if [ -n "$data" ]; then
  export_file="$(find "$data/tmp" -name 'MeshCore-One-Debug-*.txt' 2>/dev/null | sort | tail -n 1)"
  [ -z "$export_file" ] || cp "$export_file" "$out/diagnostics.txt" || warn "could not copy the diagnostics file"
  # SwiftData keeps the store in the app group when the build has one, else in the app's data.
  group="$(xcrun simctl get_app_container "$sim" "$bundle" groups 2>/dev/null | cut -f2 | head -n 1)"
  store=""
  [ -z "$group" ] || store="$(find "$group" -name default.store 2>/dev/null | head -n 1)"
  [ -n "$store" ] || store="$(find "$data" -name default.store 2>/dev/null | head -n 1)"
  if [ -n "$store" ]; then
    tables="$(sqlite3 "$store" "select name from sqlite_master where type = 'table' and name like 'Z%'
      and name not in ('Z_METADATA', 'Z_MODELCACHE', 'Z_PRIMARYKEY') order by name")" ||
      warn "could not list the store's tables"
    for table in $tables; do
      count="$(sqlite3 "$store" "select count(*) from \"$table\"")" || {
        warn "could not count $table"
        count="?"
      }
      printf '%s\t%s\n' "$table" "$count"
    done >"$out/store-summary.txt" || warn "could not write the store summary"
    # Core Data timestamps count from 2001-01-01.
    sqlite3 -separator ' ' "$store" "select strftime('%Y-%m-%d %H:%M:%f', ZTIMESTAMP + 978307200, 'unixepoch'),
      'level=' || ZLEVEL, ZCATEGORY || ':', ZMESSAGE from ZDEBUGLOGENTRY order by ZTIMESTAMP" \
      >"$out/persistent-log.txt" || warn "could not read the debug log from the store"
  fi
fi

missing=""
for artefact in persistent-log.txt store-summary.txt diagnostics.txt backend.log; do
  [ -s "$out/$artefact" ] || missing="$missing $artefact"
done
[ -n "$(find "$out/screenshots" -name '*.png')" ] || missing="$missing screenshots"

[ "$status" -eq 0 ] || echo "the flow failed (exit $status); see $out/xcodebuild.log" >&2
[ -z "$missing" ] || { echo "missing:$missing" >&2; [ "$status" -ne 0 ] || status=1; }
echo "$out"
exit "$status"
