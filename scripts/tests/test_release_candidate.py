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

    def test_wait_zero_reads_once_and_never_sleeps(self):
        reads, slept = [], []
        reason = rc.wait_for_gate("s", "o/r", "c", wait=0, poll=15,
                                  fetch=lambda *a: reads.append(1) or PENDING, sleep=slept.append)
        self.assertIn("pending", reason)
        self.assertEqual((len(reads), slept), (1, []))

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


class Dispatched(unittest.TestCase):
    """release-candidate.yml runs the script with --dispatched on main's tip: the same checks,
    but a skip ends the run red, so a dispatched run never passes without tagging."""

    COMMIT = MainSettings.COMMIT
    setUp = MainSettings.setUp

    def run_main(self, env, tags=None, tip=None, dispatched=True):
        argv = [self.COMMIT, "--project", self.project] + (["--dispatched"] if dispatched else [])
        with mock.patch.dict(os.environ, env, clear=True), \
                mock.patch.object(rc, "local_tags", return_value=tags or {}), \
                mock.patch.object(rc, "main_tip", return_value=tip or self.COMMIT), \
                mock.patch.object(rc, "wait_for_gate", return_value=None) as gate, \
                mock.patch.object(rc, "push_tag") as push, \
                mock.patch("sys.stdout") as out:
            code = rc.main(argv)
        printed = "".join(str(call.args[0]) for call in out.write.call_args_list if call.args)
        return code, gate, push, printed

    def test_after_the_window_the_dispatched_run_tags_main_tip(self):
        code, gate, push, _ = self.run_main(self.env, tags={"v0.1.5": int(rc.time.time()) - 3 * HOUR})
        self.assertEqual(code, 0)
        gate.assert_called_once()
        push.assert_called_once_with(self.env["RELEASE_TAG_SSH_URL"], self.key, self.known_hosts, "v0.1.6",
                                     self.COMMIT)

    def test_inside_the_window_the_dispatched_run_fails_and_tags_nothing(self):
        code, gate, push, printed = self.run_main(self.env, tags={"v0.1.5": int(rc.time.time()) - HOUR})
        self.assertEqual(code, 1)
        self.assertIn("::error", printed)
        self.assertIn("v0.1.5", printed)
        gate.assert_not_called()
        push.assert_not_called()

    def test_the_push_run_still_passes_on_the_same_skip(self):
        code, _, push, printed = self.run_main(self.env, tags={"v0.1.5": int(rc.time.time()) - HOUR},
                                               dispatched=False)
        self.assertEqual(code, 0)
        self.assertIn("::notice", printed)
        push.assert_not_called()

    def test_an_existing_tag_fails_the_dispatched_run(self):
        code, _, push, printed = self.run_main(self.env, tags={"v0.1.6": int(rc.time.time()) - 30 * HOUR})
        self.assertEqual(code, 1)
        self.assertIn("already exists", printed)
        push.assert_not_called()

    def test_a_commit_that_is_not_main_tip_fails_the_dispatched_run(self):
        code, gate, push, printed = self.run_main(self.env, tip="d" * 40)
        self.assertEqual(code, 1)
        self.assertIn("newer commit", printed)
        gate.assert_not_called()
        push.assert_not_called()

    def test_the_gate_is_read_once_not_waited_for(self):
        with mock.patch.dict(os.environ, self.env, clear=True), \
                mock.patch.object(rc, "local_tags", return_value={}), \
                mock.patch.object(rc, "main_tip", return_value=self.COMMIT), \
                mock.patch.object(rc, "wait_for_gate", return_value=None) as gate, \
                mock.patch.object(rc, "push_tag"), mock.patch("sys.stdout"):
            rc.main([self.COMMIT, "--project", self.project, "--dispatched"])
        self.assertEqual(gate.call_args.kwargs.get("wait"), 0)

    def test_a_newer_commit_during_the_gate_check_tags_nothing(self):
        for dispatched, code in ((True, 1), (False, 0)):
            with self.subTest(dispatched=dispatched), mock.patch.dict(os.environ, self.env, clear=True), \
                    mock.patch.object(rc, "local_tags", return_value={}), \
                    mock.patch.object(rc, "main_tip", side_effect=[self.COMMIT, "d" * 40]), \
                    mock.patch.object(rc, "wait_for_gate", return_value=None), \
                    mock.patch.object(rc, "push_tag") as push, mock.patch("sys.stdout"):
                argv = [self.COMMIT, "--project", self.project] + (["--dispatched"] if dispatched else [])
                self.assertEqual(rc.main(argv), code)
                push.assert_not_called()

    def test_a_tag_created_meanwhile_counts_only_on_this_commit(self):
        cases = ((self.COMMIT, True, 0), ("e" * 40, True, 1), ("e" * 40, False, 0))
        for on, dispatched, code in cases:
            with self.subTest(on=on[:1], dispatched=dispatched), mock.patch.dict(os.environ, self.env, clear=True), \
                    mock.patch.object(rc, "local_tags", return_value={}), \
                    mock.patch.object(rc, "main_tip", return_value=self.COMMIT), \
                    mock.patch.object(rc, "wait_for_gate", return_value=None), \
                    mock.patch.object(rc, "push_tag", side_effect=rc.subprocess.CalledProcessError(1, ["git"])), \
                    mock.patch.object(rc, "remote_has_tag", return_value=True), \
                    mock.patch.object(rc, "remote_tag_commit", return_value=on), mock.patch("sys.stdout"):
                argv = [self.COMMIT, "--project", self.project] + (["--dispatched"] if dispatched else [])
                self.assertEqual(rc.main(argv), code)

    def test_inside_the_window_the_error_says_to_dispatch_again(self):
        _, _, _, printed = self.run_main(self.env, tags={"v0.1.5": int(rc.time.time()) - HOUR})
        self.assertIn("dispatch it again once the window has passed", printed)

    def test_a_gate_that_never_reads_success_tags_nothing(self):
        with mock.patch.dict(os.environ, self.env, clear=True), \
                mock.patch.object(rc, "local_tags", return_value={}), \
                mock.patch.object(rc, "main_tip", return_value=self.COMMIT), \
                mock.patch.object(rc, "wait_for_gate", return_value="ci / gate is failure") as gate, \
                mock.patch.object(rc, "push_tag") as push, \
                mock.patch("sys.stdout"):
            code = rc.main([self.COMMIT, "--project", self.project, "--dispatched"])
        self.assertNotEqual(code, 0)
        gate.assert_called_once()
        push.assert_not_called()


class Workflow(unittest.TestCase):
    """release-candidate.yml is dispatch-only, fails on any ref but main before the secret step,
    and runs the script with --dispatched; comments do not count."""

    PATH = os.path.join(os.path.dirname(__file__), "..", "..", ".github", "workflows", "release-candidate.yml")
    CI = os.path.join(os.path.dirname(__file__), "..", "..", ".github", "workflows", "ci.yml")

    @staticmethod
    def code(path):
        with open(path, encoding="utf-8") as f:
            return [line.rstrip("\n") for line in f if line.strip() and not line.lstrip().startswith("#")]

    @staticmethod
    def block(lines, header, indent):
        """The lines under `header`, up to the next line indented `indent` spaces or less."""
        i = lines.index(header)
        out = []
        for line in lines[i + 1:]:
            if len(line) - len(line.lstrip()) <= indent:
                break
            out.append(line)
        return out

    def setUp(self):
        self.lines = self.code(self.PATH)

    def test_dispatch_is_the_only_trigger(self):
        self.assertEqual([line.strip() for line in self.block(self.lines, "on:", 0)], ["workflow_dispatch:"])

    def test_a_ref_other_than_main_fails_before_any_secret_is_read(self):
        steps = self.block(self.lines, "    steps:", 4)
        names = [line.strip() for line in steps if line.strip().startswith("- name:")]
        self.assertEqual(names[0], "- name: Only main")
        first = "\n".join(steps[:steps.index("      - name: Checkout")])
        self.assertIn('if [ "$REF" != "refs/heads/main" ]; then', first)
        self.assertIn("exit 1", first)
        self.assertNotIn("secrets.", first)
        self.assertNotIn("if: ${{", "\n".join(self.lines), "a job-level if would skip, not fail")

    def test_runs_the_script_on_the_dispatched_commit_with_dispatched(self):
        self.assertIn('python3 ci/release_candidate.py "$GITHUB_SHA" --dispatched', [line.strip() for line in self.lines])

    def test_the_tag_step_is_ci_yml_s_step_plus_dispatched(self):
        def tag_step(lines):
            i = lines.index("      - name: Tag when due")
            step = []
            for line in lines[i + 1:]:
                if line.startswith("      - ") or len(line) - len(line.lstrip()) < 8:
                    break
                step.append(line)
            return step
        mine = tag_step(self.lines)
        theirs = tag_step(self.code(self.CI))
        self.assertEqual(mine[-1], theirs[-1] + " --dispatched")
        self.assertEqual(mine[:-1], theirs[:-1])


if __name__ == "__main__":
    unittest.main()
