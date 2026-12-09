#!/bin/sh
# Runs BackendJourneyTests against a fresh app test endpoint (mecon-backend's
# mecon_reader_backend.app_test): the public Reader API facade on the same synthetic world
# a hosted test endpoint serves, with sign-ins approved by the endpoint itself.
#
# Usage: ci/backend-journey/run.sh <mecon-backend checkout> [python] [-- command ...]
# The Python must have the facade's dependencies (reader-backend/requirements.lock), and the
# checkout must have app_test's --tls-cert/--tls-key (v0.9.27 or later).
# A throwaway certificate for 127.0.0.1 is made for the run and deleted afterwards.
# With "-- command", runs that command instead of the package suite, with
# MECON_READER_JOURNEY_URL, _CA, _DOMAIN and _ALICE_TEXT set, and their TEST_RUNNER_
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

# Not -I: the module is imported from the checkout through PYTHONPATH.
PYTHONPATH="$backend/reader-backend/src" "$python" -m mecon_reader_backend.app_test \
  --origin "https://127.0.0.1:$port" --host 127.0.0.1 --port "$port" --approve-after-s 0.5 \
  --control-socket "$work/control.sock" --tls-cert "$work/cert.pem" --tls-key "$work/key.pem" &
server=$!

# The app test world (mecon_reader_backend/app_test/world.json).
export MECON_READER_JOURNEY_DOMAIN=example.org
export MECON_READER_JOURNEY_ALICE_TEXT="only Alice may read this (synthetic)"

url="https://127.0.0.1:$port/api/reader/v1"
i=0
until curl -s --cacert "$work/cert.pem" -o /dev/null "$url/session"; do
  i=$((i + 1))
  if [ "$i" -ge 60 ]; then
    echo "app test endpoint did not start within 60 s" >&2
    exit 1
  fi
  kill -0 "$server" 2>/dev/null || { echo "app test endpoint exited" >&2; exit 1; }
  sleep 1
done

if [ $# -gt 0 ]; then
  export MECON_READER_JOURNEY_URL="$url" MECON_READER_JOURNEY_CA="$work/cert.pem"
  export TEST_RUNNER_MECON_READER_JOURNEY_URL="$url" TEST_RUNNER_MECON_READER_JOURNEY_CA="$work/cert.pem"
  export TEST_RUNNER_MECON_READER_JOURNEY_DOMAIN="$MECON_READER_JOURNEY_DOMAIN"
  export TEST_RUNNER_MECON_READER_JOURNEY_ALICE_TEXT="$MECON_READER_JOURNEY_ALICE_TEXT"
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
grep -q "Test run with 3 tests in 1 suite passed" "$work/test.log" || {
  echo "the journey tests did not run" >&2
  exit 1
}
