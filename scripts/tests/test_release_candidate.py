"""The release-candidate decision: tag v<version> from a green main, at most once per two hours."""

import io
import json
import os
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "..", "ci"))
import release_candidate as rc  # noqa: E402

NOW = 1_800_000_000
HOUR = 3600


class Decide(unittest.TestCase):
    def test_new_version_with_no_recent_tag_is_tagged(self):
        self.assertEqual(rc.decide(["0.1.5", "0.1.5"], {"v0.1.4": NOW - 3 * HOUR}, NOW), ("tag", "v0.1.5"))

    def test_existing_version_tag_skips(self):
        action, reason = rc.decide(["0.1.4"], {"v0.1.4": NOW - 30 * HOUR}, NOW)
        self.assertEqual(action, "skip")
        self.assertIn("already exists", reason)

    def test_release_tag_inside_the_window_skips(self):
        action, reason = rc.decide(["0.1.5"], {"v0.1.4": NOW - HOUR}, NOW)
        self.assertEqual(action, "skip")
        self.assertIn("v0.1.4", reason)

    def test_window_edge(self):
        self.assertEqual(rc.decide(["0.1.5"], {"v0.1.4": NOW - 2 * HOUR}, NOW)[0], "tag")
        self.assertEqual(rc.decide(["0.1.5"], {"v0.1.4": NOW - 2 * HOUR + 1}, NOW)[0], "skip")

    def test_newest_recent_tag_is_named(self):
        tags = {"v0.1.3": NOW - 90 * 60, "v0.1.4": NOW - 10 * 60}
        self.assertIn("v0.1.4", rc.decide(["0.1.5"], tags, NOW)[1])

    def test_non_release_tags_do_not_hold_the_window(self):
        tags = {"v0.1.4": NOW - 5 * HOUR, "nightly": NOW - 60, "v0.1.4-rc1": NOW - 60}
        self.assertEqual(rc.decide(["0.1.5"], tags, NOW), ("tag", "v0.1.5"))

    def test_mismatched_versions_are_an_error(self):
        self.assertEqual(rc.decide(["0.1.5", "0.1.4"], {}, NOW)[0], "error")

    def test_missing_version_is_an_error(self):
        self.assertEqual(rc.decide([], {}, NOW)[0], "error")

    def test_malformed_version_is_an_error(self):
        self.assertEqual(rc.decide(["0.1"], {}, NOW)[0], "error")
        self.assertEqual(rc.decide(["0.1.5-beta"], {}, NOW)[0], "error")

    def test_a_commit_that_is_no_longer_the_tip_skips(self):
        action, reason = rc.decide(["0.1.5"], {"v0.1.4": NOW - 5 * HOUR}, NOW, is_tip=False)
        self.assertEqual(action, "skip")
        self.assertIn("newer commit", reason)

    def test_existing_tag_wins_over_tip_check(self):
        self.assertIn("already exists", rc.decide(["0.1.4"], {"v0.1.4": NOW}, NOW, is_tip=False)[1])

    def test_a_far_future_tag_does_not_hold_the_window(self):
        tags = {"v0.1.4": NOW + 3 * HOUR}
        self.assertEqual(rc.decide(["0.1.5"], tags, NOW), ("tag", "v0.1.5"))
        self.assertEqual(rc.future_tags(tags, NOW), ["v0.1.4"])

    def test_a_slightly_future_tag_counts_as_recent(self):
        self.assertEqual(rc.decide(["0.1.5"], {"v0.1.4": NOW + 60}, NOW)[0], "skip")
        self.assertEqual(rc.decide(["0.1.5"], {"v0.1.4": NOW + rc.CLOCK_SKEW_SECONDS}, NOW)[0], "skip")
        self.assertEqual(rc.decide(["0.1.5"], {"v0.1.4": NOW + rc.CLOCK_SKEW_SECONDS + 1}, NOW)[0], "tag")
        self.assertEqual(rc.future_tags({"v0.1.4": NOW + rc.CLOCK_SKEW_SECONDS}, NOW), [])
        self.assertEqual(rc.future_tags({"v0.1.4": NOW + rc.CLOCK_SKEW_SECONDS + 1}, NOW), ["v0.1.4"])


GREEN = [{"id": 1, "context": "ci / gate (push)", "status": "success"}]
PENDING = [{"id": 1, "context": "ci / gate (push)", "status": "pending"}]


class WaitForGate(unittest.TestCase):
    def test_green_after_a_retry(self):
        answers = [PENDING, GREEN]
        slept = []
        reason = rc.wait_for_gate("s", "o/r", "c", wait=60, poll=15,
                                  fetch=lambda *a: answers.pop(0), sleep=slept.append)
        self.assertIsNone(reason)
        self.assertEqual(slept, [15])

    def test_never_green_returns_the_reason(self):
        slept = []
        reason = rc.wait_for_gate("s", "o/r", "c", wait=60, poll=15, fetch=lambda *a: PENDING, sleep=slept.append)
        self.assertIn("pending", reason)
        self.assertEqual(len(slept), 4)

    def test_unreadable_statuses_never_pass(self):
        def broken(*a):
            raise OSError("down")
        reason = rc.wait_for_gate("s", "o/r", "c", wait=15, poll=15, fetch=broken, sleep=lambda s: None)
        self.assertIn("unreadable", reason)


class FakeResponse(io.BytesIO):
    def __init__(self, status):
        super().__init__(b"{}")
        self.status = status

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        return False


class CreateTag(unittest.TestCase):
    def test_request_names_tag_commit_and_repo(self):
        seen = {}

        def opener(request, timeout):
            seen["url"], seen["method"] = request.full_url, request.get_method()
            seen["body"] = json.loads(request.data)
            seen["auth"] = request.get_header("Authorization")
            return FakeResponse(201)

        rc.create_tag("https://forge.example/", "owner/repo", "secret", "v0.1.5", "a" * 40, opener=opener)
        self.assertEqual(seen["url"], "https://forge.example/api/v1/repos/owner/repo/tags")
        self.assertEqual(seen["method"], "POST")
        self.assertEqual(seen["body"]["tag_name"], "v0.1.5")
        self.assertEqual(seen["body"]["target"], "a" * 40)
        self.assertEqual(seen["auth"], "token secret")

    def test_unexpected_status_raises(self):
        with self.assertRaises(RuntimeError):
            rc.create_tag("https://forge.example", "o/r", "t", "v0.1.5", "a" * 40,
                          opener=lambda request, timeout: FakeResponse(200))

    def test_redirects_are_refused(self):
        handler = rc._NoRedirect()
        request = rc.urllib.request.Request("https://forge.example/api/v1/repos/o/r/tags", data=b"{}", method="POST")
        with self.assertRaises(rc.urllib.error.HTTPError):
            handler.redirect_request(request, None, 302, "Found", {}, "https://elsewhere.example/")


class Main(unittest.TestCase):
    def test_short_commit_is_refused(self):
        self.assertEqual(rc.main(["abc123", "--dry-run"]), 1)


if __name__ == "__main__":
    unittest.main()
