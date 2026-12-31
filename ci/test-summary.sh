#!/bin/bash
# Repeats a failed `swift test` run's failures at the end of the output. Swift Testing prints
# every test's start and pass, and the job log keeps only the last 2000 lines.
#
# Usage: ci/test-summary.sh run COMMAND...   run it, summarise if it fails, exit with its status
#        ci/test-summary.sh print LOG        summarise a saved log
set -u

summary() {
  echo
  echo "===== Failed tests ====="
  # Swift Testing: the ✘ lines and the ↳ comment lines under them. XCTest and crashes: the
  # `error:` and "Test Case ... failed" lines. At most 150 lines, issue locations first.
  awk '
    /^✘ / && !/ known issue/ { if (/ recorded an issue/) issue[++i] = $0; else other[++o] = $0; detail = / recorded an issue/; next }
    detail && /^(↳|  )/ { issue[++i] = $0; next }
    { detail = 0 }
    /^error: |: error: |: Fatal error: |^Fatal error: |^Test Case .* failed|exited with unexpected signal/ { other[++o] = $0 }
    END {
      for (n = 1; n <= i && total < 150; n++) { print issue[n]; total++ }
      for (n = 1; n <= o && total < 150; n++) { print other[n]; total++ }
      if (i + o > total) print "... " (i + o - total) " more lines not shown"
      if (!(i + o)) exit 3
    }
  ' "$1"
  if [ $? -eq 3 ]; then
    echo "No failure line recognised; the last 30 lines of the run:"
    tail -n 30 "$1"
  fi
  echo "===== End of failed tests ====="
}

case "${1:-}" in
  run)
    shift
    log=$(mktemp "${TMPDIR:-/tmp}/test-summary.XXXXXX") || exit 1
    trap 'rm -f "$log"' EXIT
    "$@" 2>&1 | tee "$log"
    status=${PIPESTATUS[0]}
    [ "$status" -eq 0 ] || summary "$log"
    exit "$status"
    ;;
  print)
    summary "${2:?usage: ci/test-summary.sh print LOG}"
    ;;
  *)
    echo "usage: ci/test-summary.sh run COMMAND... | print LOG" >&2
    exit 2
    ;;
esac
