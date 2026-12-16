#!/bin/sh
# Prints the build-cache directory for the calling job and removes stale ones.
#
# Usage: ci/cache-dir.sh [purpose]
# The runner executes jobs on the host, so a directory under the runner user's home
# outlives the job. The path is
#   $HOME/.cache/mecon-app-ci/<workflow>-<job>-<pr|main>-xcode<build>[/<purpose>]
# so two different jobs never share one writable build directory, and a new Xcode build
# starts a fresh one. Callers keep one job per directory at a time: the repository has a
# single Mac runner, which runs one job at once.
# Cache directories not used for 7 days are deleted, looking only at the direct children
# of $HOME/.cache/mecon-app-ci. This directory's own timestamp is refreshed on every call.
set -eu
[ -n "${HOME:-}" ] && [ -d "$HOME" ] || { echo "ci/cache-dir.sh: no home directory" >&2; exit 1; }
root="$HOME/.cache/mecon-app-ci"
xcode=$(xcodebuild -version 2>/dev/null | awk '/Build version/ { print $3 }' || true)
# Pull-request runs get their own directories, so a pull request's build state never
# feeds a run on main (whose gate a release relies on).
case "${GITHUB_EVENT_NAME:-local}" in
  pull_request | pull_request_target) scope=pr ;;
  *) scope=main ;;
esac
key=$(printf '%s-%s-%s-xcode%s' "${GITHUB_WORKFLOW:-local}" "${GITHUB_JOB:-job}" "$scope" "${xcode:-unknown}" | tr -c 'A-Za-z0-9._\n-' '-')
dir="$root/$key"
mkdir -p "$dir"
touch "$dir"
find "$root" -mindepth 1 -maxdepth 1 -type d -mtime +7 -exec rm -rf {} + 2>/dev/null || true
if [ -n "${1:-}" ]; then
  case "$1" in
    [!A-Za-z0-9]* | *[!A-Za-z0-9._-]*) echo "ci/cache-dir.sh: invalid purpose: $1" >&2; exit 2 ;;
  esac
  dir="$dir/$1"
  mkdir -p "$dir"
fi
printf '%s\n' "$dir"
