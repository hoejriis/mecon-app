#!/bin/sh
# Runs BackendJourneyTests against a fresh public Reader API facade on its synthetic world.
#
# Usage: ci/backend-journey/run.sh <mecon-backend checkout> [python] [-- command ...]
# The Python must have the facade's dependencies (reader-backend/requirements.lock).
# A throwaway certificate for 127.0.0.1 is made for the run and deleted afterwards.
# With "-- command", runs that command instead of the package suite, with
# MECON_READER_JOURNEY_URL and MECON_READER_JOURNEY_CA set, and their TEST_RUNNER_
# copies for an xcodebuild test host.
set -eu
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
backend="$(cd "$1" && pwd)"
shift
python=python3
if [ $# -gt 0 ] && [ "$1" != "--" ]; then
  python="$1"
  shift
fi
[ $# -gt 0 ] && [ "$1" = "--" ] && shift
port="${JOURNEY_PORT:-8787}"

work="$(mktemp -d)"
server=""
cleanup() {
  [ -n "$server" ] && kill "$server" 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT INT TERM

openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1 \
  -subj "/CN=journey loopback" -addext "subjectAltName=IP:127.0.0.1" \
  -addext "basicConstraints=critical,CA:FALSE" -addext "extendedKeyUsage=serverAuth" \
  -keyout "$work/key.pem" -out "$work/cert.pem" 2>/dev/null
chmod 600 "$work/key.pem"

"$python" -I "$here/serve.py" "$backend" "$port" "$work/cert.pem" "$work/key.pem" &
server=$!

url="https://127.0.0.1:$port/api/reader/v1"
i=0
until curl -s --cacert "$work/cert.pem" -o /dev/null "$url/session"; do
  i=$((i + 1))
  if [ "$i" -ge 60 ]; then
    echo "facade did not start within 60 s" >&2
    exit 1
  fi
  kill -0 "$server" 2>/dev/null || { echo "facade exited" >&2; exit 1; }
  sleep 1
done

if [ $# -gt 0 ]; then
  export MECON_READER_JOURNEY_URL="$url" MECON_READER_JOURNEY_CA="$work/cert.pem"
  export TEST_RUNNER_MECON_READER_JOURNEY_URL="$url" TEST_RUNNER_MECON_READER_JOURNEY_CA="$work/cert.pem"
  status=0
  "$@" || status=$?
  exit "$status"
fi

status=0
MECON_READER_JOURNEY_URL="$url" MECON_READER_JOURNEY_CA="$work/cert.pem" \
  swift test --package-path "$repo/MECONReaderAPI" --filter BackendJourneyTests ${SWIFT_TEST_FLAGS:-} \
  >"$work/test.log" 2>&1 || status=$?
cat "$work/test.log"
[ "$status" -eq 0 ] || exit "$status"
# A suite that skipped itself would also pass; require that the journey actually ran.
grep -q "Test run with 2 tests in 1 suite passed" "$work/test.log" || {
  echo "the journey tests did not run" >&2
  exit 1
}
