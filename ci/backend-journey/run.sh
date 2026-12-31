#!/bin/sh
# Runs BackendJourneyTests against a fresh app test endpoint (mecon-backend's
# mecon_reader_backend.app_test): the public Reader API facade on the same synthetic world
# a hosted test endpoint serves, with sign-ins approved by the endpoint itself.
#
# Usage: ci/backend-journey/run.sh <mecon-backend checkout> [python] [-- command ...]
# The Python must have the facade's dependencies (reader-backend/requirements.lock), and the
# checkout must have app_test's --tls-cert/--tls-key and its confirmation codes (v0.9.28 or
# later), and a world that serves the contact and channel writes (v0.9.32 or later), and the `coverage_sources` switch on (v0.9.35 or later).
# Sign-in needs the confirmation code a mailbox would show once the link is confirmed. The
# endpoint approves the link itself, and a relay hands each test address's newest code to the
# tests as a file, $MECON_READER_JOURNEY_CODES/<address>, the way a user would read it from
# the page. A code alone signs no one in: it works only with the request id the app holds.
# No code is ever printed.
# A throwaway certificate for 127.0.0.1 is made for the run and deleted afterwards.
# JOURNEY_HOST=<name> serves the endpoint under that name instead of the address literal (the
# certificate then also names it, and the origin is https://<name>:<port>): endpoint discovery's
# public catalogue lists no address literal, so its journey runs with JOURNEY_HOST=localhost.
# JOURNEY_TRUST_STORE=<file> (Linux) adds the certificate to that CA bundle for the run and puts the bundle back afterwards.
# Linux Foundation takes trust from /etc/ssl/certs/ca-certificates.crt alone, so the Linux jobs name that file of their
# throwaway container. Do not use it on a machine that is kept. On macOS the tests trust the certificate themselves.
# The endpoint's log is deleted with the run's other files, after its tail is shown on a failure.
# With JOURNEY_OUT=<folder> it is written to <folder>/backend.log instead and kept in every case.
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
host_name="${JOURNEY_HOST:-127.0.0.1}"
case "$host_name" in
  *[!A-Za-z0-9.-]*|"") echo "JOURNEY_HOST must be a host name or an address" >&2; exit 2 ;;
esac
san="IP:127.0.0.1"
[ "$host_name" = "127.0.0.1" ] || san="$san,DNS:$host_name"

work="$(mktemp -d)"
server_log="$work/server.log"
if [ -n "${JOURNEY_OUT:-}" ]; then
  mkdir -p "$JOURNEY_OUT"
  server_log="$(cd "$JOURNEY_OUT" && pwd)/backend.log"
fi
server=""
relay=""
cleanup() {
  status=$?
  # The endpoint's log is long (one line per relay call); show its tail only on a failure.
  [ "$status" -eq 0 ] || tail -n 40 "$server_log" 2>/dev/null || true
  [ -n "$relay" ] && kill "$relay" 2>/dev/null || true
  [ -n "$server" ] && kill "$server" 2>/dev/null || true
  [ ! -f "$work/trust-store" ] || cat "$work/trust-store" >"$JOURNEY_TRUST_STORE"
  rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1 \
  -subj "/CN=journey loopback" -addext "subjectAltName=$san" \
  -addext "basicConstraints=critical,CA:FALSE" -addext "extendedKeyUsage=serverAuth" \
  -keyout "$work/key.pem" -out "$work/cert.pem" 2>/dev/null
chmod 600 "$work/key.pem"
if [ -n "${JOURNEY_TRUST_STORE:-}" ]; then
  cp "$JOURNEY_TRUST_STORE" "$work/trust-store"
  cat "$work/cert.pem" >>"$JOURNEY_TRUST_STORE"
  export MECON_READER_JOURNEY_TRUST_STORE="$JOURNEY_TRUST_STORE"
fi

# Not -I: the module is imported from the checkout through PYTHONPATH.
PYTHONPATH="$backend/reader-backend/src" "$python" -m mecon_reader_backend.app_test \
  --origin "https://$host_name:$port" --host 127.0.0.1 --port "$port" --approve-after-s 0.5 \
  --control-socket "$work/control.sock" --tls-cert "$work/cert.pem" --tls-key "$work/key.pem" >"$server_log" 2>&1 &
server=$!

# Writes the newest confirmation code of each test address to $work/codes/<address>, and
# removes the file when the address has no unconfirmed code any more (relay_codes.py). One
# long-lived process: a relay that started Python for every call fell tens of seconds behind
# on a runner busy with the app suite.
codes_dir="$work/codes"
mkdir -p "$codes_dir"
PYTHONPATH="$backend/reader-backend/src" "$python" "$here/relay_codes.py" "$work/control.sock" "$codes_dir" \
  alice@example.org carol@example.org dora@example.org >/dev/null 2>&1 &
relay=$!

# The app test world (mecon_reader_backend/app_test/world.json).
export MECON_READER_JOURNEY_DOMAIN=example.org
export MECON_READER_JOURNEY_ALICE_TEXT="only Alice may read this (synthetic)"
export MECON_READER_JOURNEY_CODES="$codes_dir"

url="https://$host_name:$port/api/reader/v1"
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
"$here/require-tests.sh" "$work/test.log" 11
