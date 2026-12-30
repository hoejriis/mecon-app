#!/bin/sh
# Delivers a push payload to the app in a booted simulator, without APNs.
#
# Usage: scripts/push_sim.sh <bundle id> <payload.apns>
#
#   PUSH_SIM   UDID of the simulator (default: booted)
#
# Sample payloads are in MC1Tests/Fixtures/push. A Debug build's bundle id is
# io.github.hoejriis.mecon.dev.
set -eu
if [ $# -ne 2 ] || [ ! -f "$2" ]; then
  echo "usage: scripts/push_sim.sh <bundle id> <payload.apns>" >&2
  exit 2
fi
exec xcrun simctl push "${PUSH_SIM:-booted}" "$1" "$2"
