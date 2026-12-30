#!/usr/bin/env python3
"""Wait for App Store Connect to finish processing an uploaded build, and record how it ended.

It asks the App Store Connect API for the build's processingState until that is VALID (exit 0) or
INVALID or FAILED (exit 1). After the time limit it warns with the last state and exits 0: the
upload itself succeeded. The result is one line, also written as the step output `line`.

Only states and ids are printed, never the key, the token or a header. Standard library only; the
ES256 signature is made by the `openssl` command.

    python3 scripts/testflight_status.py --key key.p8 --key-id ID --issuer-id ID \\
        --bundle-id BUNDLE --build 12 --version 1.2.3 --commit abc1234
"""

import argparse
import base64
import datetime
import json
import os
import re
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

API = "https://api.appstoreconnect.apple.com"
# Apple accepts at most 1200; the margin is for clock skew. A token is made for each request.
TOKEN_SECONDS = 600
TIMEOUT_SECONDS = 25 * 60
POLL_SECONDS = 60
# A refused key or a wrong request does not start working by waiting on the runner.
MAX_REFUSALS = 5
PERMANENT_CODES = (400, 401, 403, 404)
FAILED_STATES = ("INVALID", "FAILED")
# Before the build shows up in the list at all.
NOT_LISTED = "NOT_LISTED"


class ApiError(Exception):
    """A request that gave no usable answer. `code` is the HTTP status, if there was one.
    `permanent` marks an answer that waiting is not expected to change."""

    def __init__(self, what, code=None, permanent=False):
        super().__init__(what)
        self.code = code
        self.permanent = permanent or code in PERMANENT_CODES


def b64url(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def der_to_raw(der):
    """An ECDSA P-256 signature from DER (SEQUENCE of two INTEGERs) to 64 bytes, r then s."""

    def element(data, tag):
        """(content, rest) of the element at the start of `data`."""
        if len(data) < 2 or data[0] != tag:
            raise ValueError("not a DER ECDSA signature")
        # A P-256 signature is at most 72 bytes, so every length has the one-byte form.
        length = data[1]
        if length > 127 or len(data) < 2 + length:
            raise ValueError("not a DER ECDSA signature")
        return data[2:2 + length], data[2 + length:]

    pair, rest = element(der, 0x30)
    r, tail = element(pair, 0x02)
    s, extra = element(tail, 0x02)
    if rest or extra:
        raise ValueError("not a DER ECDSA signature")
    # DER drops leading zero bytes and adds one when the top bit is set; raw is fixed width.
    parts = [int.from_bytes(part, "big") for part in (r, s)]
    if any(part >= 1 << 256 for part in parts):
        raise ValueError("not a P-256 signature")
    return b"".join(part.to_bytes(32, "big") for part in parts)


def make_token(key_path, key_id, issuer_id, now):
    header = {"alg": "ES256", "kid": key_id, "typ": "JWT"}
    claims = {"iss": issuer_id, "iat": int(now), "exp": int(now) + TOKEN_SECONDS, "aud": "appstoreconnect-v1"}
    message = ".".join(b64url(json.dumps(part, separators=(",", ":")).encode()) for part in (header, claims))
    signed = subprocess.run(["openssl", "dgst", "-sha256", "-sign", key_path], input=message.encode(),
                            capture_output=True, check=True, timeout=30)
    return f"{message}.{b64url(der_to_raw(signed.stdout))}"


class NoRedirect(urllib.request.HTTPRedirectHandler):
    """urllib would send the Authorization header on to wherever a redirect points."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None  # so the 3xx is raised as an HTTPError


OPENER = urllib.request.build_opener(NoRedirect)


def http_get(url, headers):
    """The response body of a GET."""
    try:
        with OPENER.open(urllib.request.Request(url, headers=headers), timeout=30) as response:
            return response.read()
    except urllib.error.HTTPError as error:
        raise ApiError(f"HTTP {error.code}", error.code) from None
    except Exception as error:  # no connection, a timeout, a broken response; the text is not printed
        raise ApiError(type(error).__name__) from None


class Builds:
    """The two calls the status needs. `token` returns a fresh JWT."""

    def __init__(self, token, get=http_get):
        self.token = token
        self.get = get
        self.app = None

    def data(self, path, query):
        url = f"{API}{path}?{urllib.parse.urlencode(query)}"
        body = self.get(url, {"Authorization": f"Bearer {self.token()}", "Accept": "application/json"})
        try:
            items = json.loads(body)["data"]
            found = [(item["id"], item["attributes"]) for item in items]
        except (ValueError, KeyError, TypeError):
            raise ApiError("unreadable answer") from None
        if not all(isinstance(attributes, dict) for _, attributes in found):
            raise ApiError("unreadable answer")
        return found

    def state(self, bundle_id, version, build):
        if self.app is None:
            # The filter can match more than the exact id, so compare it here.
            apps = [i for i, a in self.data("/v1/apps", {"filter[bundleId]": bundle_id})
                    if a.get("bundleId") == bundle_id]
            if not apps:
                raise ApiError("no app with this bundle id", permanent=True)
            # It is printed and sent back in the next query.
            if not (isinstance(apps[0], str) and re.fullmatch(r"[0-9]+", apps[0])):
                raise ApiError("unreadable answer")
            self.app = apps[0]
            print(f"app id {self.app}")
        found = self.data("/v1/builds", {"filter[app]": self.app, "filter[version]": build,
                                         "filter[preReleaseVersion.version]": version})
        if not found:
            return NOT_LISTED
        state = str(found[0][1].get("processingState"))
        return state if re.fullmatch(r"[A-Z_]+", state) else "UNKNOWN"


def wait(ask, timeout=TIMEOUT_SECONDS, interval=POLL_SECONDS, clock=time.monotonic, sleep=time.sleep):
    """Poll `ask()` until the state is final or the time is up: (last state, whether it is final)."""
    deadline = clock() + timeout
    last, refusals = "UNKNOWN", 0
    while True:
        try:
            state = ask()
            refusals = 0
            if state != last:
                print(f"processingState={state}", flush=True)
            last = state
            if state == "VALID" or state in FAILED_STATES:
                return state, True
        except ApiError as error:
            print(f"App Store Connect gave no state: {error}", flush=True)
            refusals = refusals + 1 if error.permanent else 0
            if refusals >= MAX_REFUSALS:
                return last, False
        left = deadline - clock()
        if left <= 0:
            return last, False
        sleep(min(interval, left))


def result_line(build, version, commit, state, when):
    return f"TestFlight build {build} ({version}, {commit}) processingState={state} at {when:%Y-%m-%dT%H:%M:%SZ}"


def append(variable, text):
    path = os.environ.get(variable)
    if path:
        with open(path, "a", encoding="utf-8") as f:
            f.write(text + "\n")


def main(argv=None, get=http_get, clock=time.monotonic, sleep=time.sleep):
    parser = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    for name in ("key", "key-id", "issuer-id", "bundle-id", "build", "version", "commit"):
        parser.add_argument(f"--{name}", required=True)
    args = parser.parse_args(argv)

    def token():
        try:
            return make_token(args.key, args.key_id, args.issuer_id, time.time())
        except (OSError, ValueError, subprocess.SubprocessError) as error:
            raise ApiError(f"cannot sign the token ({type(error).__name__})", permanent=True) from None

    builds = Builds(token, get)
    state, final = wait(lambda: builds.state(args.bundle_id, args.version, args.build), clock=clock, sleep=sleep)
    line = result_line(args.build, args.version, args.commit, state, datetime.datetime.now(datetime.timezone.utc))
    print(line)
    append("GITHUB_OUTPUT", f"line={line}")
    append("GITHUB_STEP_SUMMARY", line)
    if state in FAILED_STATES:
        print(f"::error::App Store Connect could not process build {args.build}: {state}")
        return 1
    if not final:
        print(f"::warning::gave up waiting for App Store Connect to process build {args.build}; last state {state}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
