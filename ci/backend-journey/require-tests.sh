#!/bin/sh
# Fails unless a `swift test` log says that exactly <count> tests of one suite ran and passed. A suite that skipped itself also
# ends green, and Swift Testing counts its skipped tests in "Test run with N tests … passed"; one that this platform does not
# compile ends green with 0 tests.
#
# Usage: ci/backend-journey/require-tests.sh <log> <count>
set -eu
case "$2" in
  ''|0|*[!0-9]*) echo "the count must be a positive number" >&2; exit 2 ;;
esac
if grep -E '(^|[^"])(Suite [^ ]+|Suite ".*"|Test [^ "]+|Test ".*") skipped(:|\.|$)' "$1" >&2; then
  echo "tests were skipped" >&2
  exit 1
fi
grep -qE "(^|[^0-9])Test run with $2 tests? in 1 suite passed" "$1" || {
  echo "expected $2 tests in 1 suite; the log says: $(grep -oE 'Test run with .*' "$1" | tail -n 1 || true)" >&2
  exit 1
}
