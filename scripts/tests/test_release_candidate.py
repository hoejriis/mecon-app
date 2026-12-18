"""The release-candidate decision: tag v<version> from a green main, at most once per two hours."""

import os
import sys
import tempfile
import unittest
from unittest import mock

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


class PushTag(unittest.TestCase):
    def calls(self, **kw):
        seen = []
        rc.push_tag(kw.get("url", "ssh://git@forge.example:2222/owner/repo.git"), "/tmp/k ey", "/tmp/kh",
                    kw.get("tag", "v0.1.5"), kw.get("commit", "a" * 40),
                    run=lambda argv, **opts: seen.append((argv, opts)))
        return seen

    def test_annotated_tag_on_the_commit_then_push_of_that_tag_only(self):
        (tag_argv, tag_opts), (push_argv, push_opts) = self.calls()
        self.assertEqual(tag_argv[-6:], ["tag", "-a", "v0.1.5", "-m", "Release v0.1.5", "a" * 40])
        self.assertTrue(tag_opts["check"])
        self.assertEqual(push_argv, ["git", "push", "ssh://git@forge.example:2222/owner/repo.git",
                                     "refs/tags/v0.1.5:refs/tags/v0.1.5"])
        self.assertTrue(push_opts["check"])

    def test_ssh_uses_only_the_key_and_the_pinned_host(self):
        ssh = self.calls()[1][1]["env"]["GIT_SSH_COMMAND"]
        self.assertIn("-i '/tmp/k ey'", ssh)
        for option in ("IdentitiesOnly=yes", "BatchMode=yes", "UserKnownHostsFile=/tmp/kh",
                       "StrictHostKeyChecking=yes"):
            self.assertIn(option, ssh)

    def test_refuses_what_is_not_a_release_tag_full_commit_or_ssh_url(self):
        for kw in ({"tag": "v0.1"}, {"tag": "--force"}, {"commit": "a" * 39}, {"commit": "A" * 40},
                   {"url": "https://forge.example/owner/repo.git"}, {"url": "-oProxyCommand=x"}):
            with self.subTest(**kw), self.assertRaises(ValueError):
                self.calls(**kw)

    def test_a_failed_push_raises(self):
        def run(argv, **opts):
            if argv[1] == "push":
                raise rc.subprocess.CalledProcessError(1, argv)
        with self.assertRaises(rc.subprocess.CalledProcessError):
            rc.push_tag("ssh://h/r.git", "k", "kh", "v0.1.5", "a" * 40, run=run)


class Main(unittest.TestCase):
    def test_short_commit_is_refused(self):
        self.assertEqual(rc.main(["abc123", "--dry-run"]), 1)


class MainSettings(unittest.TestCase):
    """Without every setting the job tags nothing: it returns 1 before the gate wait and the push."""

    COMMIT = "c" * 40

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.project = os.path.join(tmp.name, "project.yml")
        with open(self.project, "w") as f:
            f.write("MARKETING_VERSION: 0.1.6\n")
        self.key = os.path.join(tmp.name, "key")
        with open(self.key, "w") as f:
            f.write("private key\n")
        self.known_hosts = os.path.join(tmp.name, "known_hosts")
        with open(self.known_hosts, "w") as f:
            f.write("[forge.example]:2222 ssh-ed25519 AAAA\n")
        self.empty = os.path.join(tmp.name, "empty")
        with open(self.empty, "w") as f:
            f.write("\n")
        self.env = {"GITHUB_SERVER_URL": "https://forge.example", "GITHUB_REPOSITORY": "owner/repo",
                    "RELEASE_TAG_SSH_URL": "ssh://git@forge.example:2222/owner/repo.git",
                    "RELEASE_TAG_KEY_FILE": self.key, "RELEASE_TAG_KNOWN_HOSTS_FILE": self.known_hosts}
        for target, value in (("local_tags", {}), ("main_tip", self.COMMIT)):
            patcher = mock.patch.object(rc, target, return_value=value)
            patcher.start()
            self.addCleanup(patcher.stop)

    def run_main(self, env):
        with mock.patch.dict(os.environ, env, clear=True), \
                mock.patch.object(rc, "wait_for_gate", return_value=None) as gate, \
                mock.patch.object(rc, "push_tag") as push:
            code = rc.main([self.COMMIT, "--project", self.project])
        return code, gate, push

    def test_all_settings_push_the_tag(self):
        code, gate, push = self.run_main(self.env)
        self.assertEqual(code, 0)
        gate.assert_called_once()
        push.assert_called_once_with(self.env["RELEASE_TAG_SSH_URL"], self.key, self.known_hosts, "v0.1.6",
                                     self.COMMIT)

    def test_each_unset_setting_tags_nothing(self):
        for name in self.env:
            with self.subTest(unset=name):
                env = {k: v for k, v in self.env.items() if k != name}
                code, gate, push = self.run_main(env)
                self.assertEqual(code, 1)
                gate.assert_not_called()
                push.assert_not_called()

    def test_an_empty_key_or_known_hosts_file_tags_nothing(self):
        for name in ("RELEASE_TAG_KEY_FILE", "RELEASE_TAG_KNOWN_HOSTS_FILE"):
            with self.subTest(empty=name):
                code, gate, push = self.run_main(dict(self.env, **{name: self.empty}))
                self.assertEqual(code, 1)
                gate.assert_not_called()
                push.assert_not_called()


if __name__ == "__main__":
    unittest.main()
