"""The TestFlight processing poller: signature conversion, token, polling. No network, no real key."""

import base64
import contextlib
import email.message
import io
import json
import os
import subprocess
import sys
import tempfile
import unittest
import urllib.error
import urllib.parse
import urllib.request
import urllib.response
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import testflight_status as status  # noqa: E402


def integer(content):
    return bytes([0x02, len(content)]) + content


def signature(r, s):
    body = integer(r) + integer(s)
    return bytes([0x30, len(body)]) + body


def openssl(*args, **kwargs):
    return subprocess.run(["openssl", *args], capture_output=True, check=True, timeout=30, **kwargs)


def make_key(directory):
    """A throwaway P-256 key in PKCS#8 form, the form of an App Store Connect key, and its public half."""
    ec, key, public = (os.path.join(directory, n) for n in ("ec.pem", "key.p8", "public.pem"))
    openssl("ecparam", "-genkey", "-name", "prime256v1", "-noout", "-out", ec)
    openssl("pkcs8", "-topk8", "-nocrypt", "-in", ec, "-out", key)
    openssl("ec", "-in", ec, "-pubout", "-out", public)
    return key, public


def decode(part):
    return base64.urlsafe_b64decode(part + "=" * (-len(part) % 4))


class DerToRaw(unittest.TestCase):
    def test_full_width_values(self):
        r, s = b"\x11" * 32, b"\x22" * 32
        self.assertEqual(status.der_to_raw(signature(r, s)), r + s)

    def test_the_sign_byte_is_dropped(self):
        r, s = b"\x80" + b"\x01" * 31, b"\xff" * 32
        self.assertEqual(status.der_to_raw(signature(b"\x00" + r, b"\x00" + s)), r + s)

    def test_short_values_are_padded(self):
        raw = status.der_to_raw(signature(b"\x05", b"\x7f" * 30))
        self.assertEqual(raw, b"\x00" * 31 + b"\x05" + b"\x00" * 2 + b"\x7f" * 30)
        self.assertEqual(len(raw), 64)

    def test_anything_else_is_refused(self):
        good = signature(b"\x01", b"\x02")
        for bad in (b"", good[:-1], good + b"\x00", b"\x31" + good[1:],
                    signature(b"\x01" * 33, b"\x02")):
            with self.assertRaises(ValueError, msg=bad.hex()):
                status.der_to_raw(bad)


class Token(unittest.TestCase):
    def test_base64url_without_padding(self):
        self.assertEqual(status.b64url(b"\xfb\xff"), "-_8")

    def test_header_claims_and_signature(self):
        with tempfile.TemporaryDirectory() as directory:
            key, public = make_key(directory)
            header, claims, sig = status.make_token(key, "KEYID", "issuer-1", 1000.7).split(".")
            self.assertEqual(json.loads(decode(header)), {"alg": "ES256", "kid": "KEYID", "typ": "JWT"})
            self.assertEqual(json.loads(decode(claims)),
                             {"iss": "issuer-1", "iat": 1000, "exp": 1600, "aud": "appstoreconnect-v1"})
            raw = decode(sig)
            self.assertEqual(len(raw), 64)
            for part in (header, claims, sig):
                self.assertRegex(part, r"^[A-Za-z0-9_-]+$")
            # Back to DER, which is what openssl verifies.
            parts = []
            for half in (raw[:32], raw[32:]):
                half = half.lstrip(b"\x00") or b"\x00"
                parts.append(b"\x00" + half if half[0] & 0x80 else half)
            der = os.path.join(directory, "sig.der")
            with open(der, "wb") as f:
                f.write(signature(*parts))
            out = openssl("dgst", "-sha256", "-verify", public, "-signature", der,
                          input=f"{header}.{claims}".encode())
            self.assertIn(b"Verified OK", out.stdout)


class Clock:
    def __init__(self):
        self.now, self.slept = 0.0, []

    def __call__(self):
        return self.now

    def sleep(self, seconds):
        self.slept.append(seconds)
        self.now += seconds


class FakeApi:
    """Stands in for the GET: one app, and a build whose state follows `states` (the last repeats).
    None is a build not yet listed; an ApiError is raised."""

    def __init__(self, *states):
        self.states, self.urls = list(states), []

    def __call__(self, url, headers):
        self.urls.append(url)
        assert headers["Authorization"] == "Bearer secret-token"
        if urllib.parse.urlsplit(url).path == "/v1/apps":
            return json.dumps({"data": [{"id": "wrong", "attributes": {"bundleId": "a.b.widgets"}},
                                        {"id": "42", "attributes": {"bundleId": "a.b"}}]}).encode()
        state = self.states.pop(0) if len(self.states) > 1 else self.states[0]
        if isinstance(state, Exception):
            raise state
        data = [] if state is None else [{"id": "b1", "attributes": {"processingState": state}}]
        return json.dumps({"data": data}).encode()


class Polling(unittest.TestCase):
    def run_main(self, api):
        clock, out = Clock(), io.StringIO()
        with tempfile.TemporaryDirectory() as directory:
            output = os.path.join(directory, "output")
            env = {"GITHUB_OUTPUT": output, "GITHUB_STEP_SUMMARY": ""}
            argv = ["--key", "k", "--key-id", "KEYID", "--issuer-id", "ISSUER", "--bundle-id", "a.b",
                    "--build", "12", "--version", "1.2.3", "--commit", "abc1234"]
            with mock.patch.dict(os.environ, env), contextlib.redirect_stdout(out), \
                    mock.patch.object(status, "make_token", return_value="secret-token"):
                code = status.main(argv, get=api, clock=clock, sleep=clock.sleep)
            with open(output, encoding="utf-8") as f:
                written = f.read()
        self.assertNotIn("secret-token", out.getvalue() + written)
        return code, out.getvalue(), written, clock

    def test_polls_until_valid(self):
        api = FakeApi(None, "PROCESSING", status.ApiError("HTTP 500", 500), "VALID")
        code, out, written, clock = self.run_main(api)
        self.assertEqual(code, 0)
        self.assertEqual(clock.slept, [60, 60, 60])
        self.assertRegex(written, r"^line=TestFlight build 12 \(1\.2\.3, abc1234\) processingState=VALID "
                                  r"at \d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ\n$")
        self.assertIn(written[len("line="):], out)
        self.assertNotIn("::warning::", out)
        query = urllib.parse.parse_qs(urllib.parse.urlsplit(api.urls[-1]).query)
        self.assertEqual(query, {"filter[app]": ["42"], "filter[version]": ["12"],
                                 "filter[preReleaseVersion.version]": ["1.2.3"]})
        self.assertEqual(sum("/v1/apps" in u for u in api.urls), 1)

    def test_invalid_and_failed_fail_the_step(self):
        for state in ("INVALID", "FAILED"):
            code, out, written, _ = self.run_main(FakeApi("PROCESSING", state))
            self.assertEqual(code, 1, state)
            self.assertIn(f"processingState={state} at", written)
            self.assertIn("::error::", out)

    def test_the_time_limit_warns_with_the_last_state(self):
        code, out, written, clock = self.run_main(FakeApi("PROCESSING"))
        self.assertEqual(code, 0)
        self.assertEqual(clock.now, 1500)
        self.assertRegex(out, r"::warning::.*last state PROCESSING")
        self.assertIn("processingState=PROCESSING at", written)

    def test_a_refused_key_gives_up_early_with_a_warning(self):
        code, out, _, clock = self.run_main(FakeApi(status.ApiError("HTTP 401", 401)))
        self.assertEqual(code, 0)
        self.assertEqual(len(clock.slept), status.MAX_REFUSALS - 1)
        self.assertRegex(out, r"::warning::.*last state UNKNOWN")

    def test_a_signing_failure_gives_up_without_openssl_output(self):
        failure = subprocess.CalledProcessError(1, ["openssl", "-sign", "key-path"], b"openssl-out", b"openssl-err")
        clock, out = Clock(), io.StringIO()
        argv = ["--key", "k", "--key-id", "KEYID", "--issuer-id", "ISSUER", "--bundle-id", "a.b",
                "--build", "12", "--version", "1.2.3", "--commit", "abc1234"]
        api = FakeApi("VALID")
        with mock.patch.dict(os.environ, {"GITHUB_OUTPUT": "", "GITHUB_STEP_SUMMARY": ""}), \
                contextlib.redirect_stdout(out), mock.patch.object(status, "make_token", side_effect=failure):
            self.assertEqual(status.main(argv, get=api, clock=clock, sleep=clock.sleep), 0)
        self.assertIn("cannot sign the token (CalledProcessError)", out.getvalue())
        for text in ("openssl", "key-path"):
            self.assertNotIn(text, out.getvalue())
        self.assertEqual(len(clock.slept), status.MAX_REFUSALS - 1)
        self.assertEqual(api.urls, [])


class Refusals(unittest.TestCase):
    def wait(self, *answers):
        """(wait()'s result, how often it asked) for these answers, the last one repeating."""
        answers, asked, clock = list(answers), [], Clock()

        def ask():
            asked.append(None)
            answer = answers.pop(0) if len(answers) > 1 else answers[0]
            if isinstance(answer, Exception):
                raise answer
            return answer

        with contextlib.redirect_stdout(io.StringIO()):
            result = status.wait(ask, clock=clock, sleep=clock.sleep)
        return result, len(asked)

    def test_permanent_errors_end_the_wait(self):
        for code in (400, 401, 403, 404):
            result = self.wait("PROCESSING", status.ApiError(f"HTTP {code}", code))
            self.assertEqual(result, (("PROCESSING", False), 1 + status.MAX_REFUSALS), code)

    def test_other_errors_do_not_count(self):
        for error in (status.ApiError("HTTP 500", 500), status.ApiError("TimeoutError"),
                      status.ApiError("HTTP 302", 302), status.ApiError("unreadable answer")):
            result = self.wait(*[error] * (2 * status.MAX_REFUSALS), "VALID")
            self.assertEqual(result, (("VALID", True), 2 * status.MAX_REFUSALS + 1), str(error))

    def test_an_answer_resets_the_count(self):
        almost = [status.ApiError("HTTP 401", 401)] * (status.MAX_REFUSALS - 1)
        result = self.wait(*almost, "PROCESSING", *almost, "VALID")
        self.assertEqual(result, (("VALID", True), 2 * status.MAX_REFUSALS))

    def test_no_app_with_the_bundle_id_ends_the_wait(self):
        asked, clock = [], Clock()

        def get(url, headers):
            asked.append(url)
            return b'{"data": []}'

        builds = status.Builds(lambda: "t", get)
        with contextlib.redirect_stdout(io.StringIO()):
            result = status.wait(lambda: builds.state("a.b", "1.2.3", "12"), clock=clock, sleep=clock.sleep)
        self.assertEqual(result, ("UNKNOWN", False))
        self.assertEqual(len(asked), status.MAX_REFUSALS)


class Answers(unittest.TestCase):
    def builds(self, app_id="42", attributes=None):
        """A Builds whose one build has `attributes`, and the URLs it asked for."""
        urls = []

        def get(url, headers):
            urls.append(url)
            if urllib.parse.urlsplit(url).path == "/v1/apps":
                item = {"id": app_id, "attributes": {"bundleId": "a.b"}}
            else:
                item = {"id": "b1", "attributes": attributes}
            return json.dumps({"data": [item]}).encode()

        return status.Builds(lambda: "t", get), urls

    def state(self, builds):
        with contextlib.redirect_stdout(io.StringIO()):
            return builds.state("a.b", "1.2.3", "12")

    def assert_unreadable(self, builds):
        with self.assertRaises(status.ApiError) as caught:
            self.state(builds)
        self.assertEqual(str(caught.exception), "unreadable answer")

    def test_attributes_that_are_not_an_object(self):
        for attributes in (None, [], "VALID", 1):
            self.assert_unreadable(self.builds(attributes=attributes)[0])

    def test_an_app_id_that_is_not_a_number(self):
        for app_id in ("4a", "", "42\n::error::x", None, 42):
            builds, urls = self.builds(app_id=app_id)
            self.assert_unreadable(builds)
            self.assertIsNone(builds.app)
            self.assertEqual(len(urls), 1, repr(app_id))

    def test_a_strange_state_is_unknown(self):
        for state in ("VALID\n::error::x", "valid", "", None):
            builds = self.builds(attributes={"processingState": state})[0]
            self.assertEqual(self.state(builds), "UNKNOWN", repr(state))


class HttpGet(unittest.TestCase):
    """http_get through its real opener, with the HTTPS transport faked: nothing is sent."""

    def get(self, transport):
        with mock.patch.object(urllib.request.HTTPSHandler, "https_open", transport):
            with self.assertRaises(status.ApiError) as caught:
                status.http_get("https://api.invalid/v1/apps", {"Authorization": "Bearer secret-token"})
        return caught.exception

    def test_an_http_error_is_only_its_code(self):
        def transport(handler, request):
            raise urllib.error.HTTPError(request.full_url, 500, "secret-message", {}, io.BytesIO(b"secret-body"))

        error = self.get(transport)
        self.assertEqual((str(error), error.code), ("HTTP 500", 500))

    def test_another_error_is_only_its_type(self):
        def transport(handler, request):
            raise RuntimeError("secret-message")

        error = self.get(transport)
        self.assertEqual((str(error), error.code), ("RuntimeError", None))

    def test_a_redirect_is_not_followed(self):
        for code in (301, 302, 303, 307, 308):
            asked = []

            def transport(handler, request):
                asked.append(request.full_url)
                first = len(asked) == 1
                headers = email.message.Message()  # any letter case, as in a real response
                if first:
                    headers["Location"] = "https://elsewhere.invalid/"
                response = urllib.response.addinfourl(io.BytesIO(b""), headers, request.full_url,
                                                      code if first else 200)
                response.msg = "faked"
                return response

            # Python before 3.11 does not follow a 308 by itself; it is refused all the same.
            error = self.get(transport)
            self.assertEqual((str(error), error.code), (f"HTTP {code}", code))
            self.assertEqual(asked, ["https://api.invalid/v1/apps"])


if __name__ == "__main__":
    unittest.main()
