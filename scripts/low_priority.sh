#!/bin/sh
# Runs a command at the lowest CPU priority on a developer's machine, so a CI job on the same
# host keeps the CPU: a local build beside a CI job has made the job's timing-bound tests fail.
# In CI (CI or GITHUB_ACTIONS set) or with MC1_LOCAL_PRIORITY=normal the command runs as is.
# nice -n 19, not macOS's taskpolicy -b: background QoS also throttles disk and slowed local
# runs past their own time limits on a busy host. See docs/Testing.md.
#
# Usage: scripts/low_priority.sh <command...>
if [ "$#" -eq 0 ]; then
  echo "usage: low_priority.sh <command...>" >&2
  exit 64
fi
if [ -n "${CI:-}" ] || [ -n "${GITHUB_ACTIONS:-}" ] || [ "${MC1_LOCAL_PRIORITY:-}" = normal ]; then
  exec "$@"
fi
if command -v nice >/dev/null 2>&1; then
  exec nice -n 19 "$@"
fi
exec "$@"
