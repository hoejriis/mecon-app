#!/bin/sh
# Runs BackendJourneyTests against a fresh app test endpoint (mecon-backend's
# mecon_reader_backend.app_test): the public Reader API facade on the same synthetic world
# a hosted test endpoint serves, with sign-ins approved by the endpoint itself.
#
# Usage: ci/backend-journey/run.sh <mecon-backend checkout> [python] [-- command ...]
# The Python must have the facade's dependencies (reader-backend/requirements.lock), and the
# checkout must have app_test's --tls-cert/--tls-key and its confirmation codes (v0.9.28 or later).
# Sign-in needs the confirmation code a mailbox would show once the link is confirmed. The
# endpoint approves the link itself, and a relay hands each test address's newest code to the
# tests as a file, $MECON_READER_JOURNEY_CODES/<address>, the way a user would read it from
# the page. A code alone signs no one in: it works only with the request id the app holds.
# No code is ever printed.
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
relay=""
cleanup() {
  status=$?
  # The endpoint's log is long (one line per relay call); show its tail only on a failure.
  [ "$status" -eq 0 ] || tail -n 40 "$work/server.log" 2>/dev/null || true
  [ -n "$relay" ] && kill "$relay" 2>/dev/null || true
  [ -n "$server" ] && kill "$server" 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1 \
  -subj "/CN=journey loopback" -addext "subjectAltName=IP:127.0.0.1" \
  -addext "basicConstraints=critical,CA:FALSE" -addext "extendedKeyUsage=serverAuth" \
  -keyout "$work/key.pem" -out "$work/cert.pem" 2>/dev/null
chmod 600 "$work/key.pem"

# Not -I: the module is imported from the checkout through PYTHONPATH.
PYTHONPATH="$backend/reader-backend/src" "$python" -m mecon_reader_backend.app_test \
  --origin "https://127.0.0.1:$port" --host 127.0.0.1 --port "$port" --approve-after-s 0.5 \
  --control-socket "$work/control.sock" --tls-cert "$work/cert.pem" --tls-key "$work/key.pem" >"$work/server.log" 2>&1 &
server=$!

# Writes the newest confirmation code of each test address to $work/codes/<address> (through a
# temporary file and a rename, so a reader never sees half a code), and removes the file when
# the address has no unconfirmed code any more, so a stale code is never read.
codes_dir="$work/codes"
mkdir -p "$codes_dir"
relay_codes() {
  while :; do
    for address in alice@example.org carol@example.org dora@example.org; do
      answer="$(PYTHONPATH="$backend/reader-backend/src" "$python" -m mecon_reader_backend.app_test ctl \
        --control-socket "$work/control.sock" code "$address" 2>/dev/null)" || answer=""
      code="$(printf '%s' "$answer" | "$python" -c '
import json, sys
try:
    answer = json.load(sys.stdin)
    codes = answer["codes"] if answer.get("ok") else []
except Exception:
    codes = None
if codes is None:
    sys.exit(3)
sys.stdout.write(codes[-1] if codes else "")
' 2>/dev/null)" && rc=0 || rc=$?
      [ "$rc" -eq 3 ] && continue
      if [ -n "$code" ]; then
        printf '%s' "$code" >"$codes_dir/.$address.tmp" && mv "$codes_dir/.$address.tmp" "$codes_dir/$address"
      else
        rm -f "$codes_dir/$address"
      fi
    done
    sleep 0.3
  done
}
relay_codes &
relay=$!

# The app test world (mecon_reader_backend/app_test/world.json).
export MECON_READER_JOURNEY_DOMAIN=example.org
export MECON_READER_JOURNEY_ALICE_TEXT="only Alice may read this (synthetic)"
export MECON_READER_JOURNEY_CODES="$codes_dir"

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
  export TEST_RUNNER_MECON_READER_JOURNEY_CODES="$codes_dir"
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
