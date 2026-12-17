"""ci/push_tested_tree.py: a push to main skips the Mac jobs only for a tree its pull request already tested."""

import io
import os
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "..", "ci"))
import push_tested_tree as ptt  # noqa: E402

PUSHED = "a" * 40
HEAD = "b" * 40
SUBJECT = "Nodes opens on All (#60)"


def pull(**override):
    data = {"number": 60, "merged": True, "merge_commit_sha": PUSHED, "head": {"sha": HEAD}}
    data.update(override)
    return data


def gate(state, row_id=1, context=ptt.PR_GATE):
    return {"id": row_id, "context": context, "status": state}


def decide(subject=SUBJECT, trees=None, pull_data=None, head_ref=HEAD, statuses=None):
    trees = trees if trees is not None else {PUSHED: "t1", HEAD: "t1"}
    return ptt.decide(PUSHED, subject, lambda sha: trees[sha], lambda n: pull_data if pull_data is not None else pull(),
                      lambda n: head_ref, lambda sha: statuses if statuses is not None else [gate("success")])


class Decide(unittest.TestCase):
    def test_same_tree_and_green_gate_skips(self):
        tested, reason = decide()
        self.assertTrue(tested)
        self.assertIn("60", reason)

    def test_different_tree_runs(self):
        tested, reason = decide(trees={PUSHED: "t1", HEAD: "t2"})
        self.assertFalse(tested)
        self.assertIn("tree differs", reason)

    def test_gate_not_green_runs(self):
        for state in ("failure", "pending", "error"):
            with self.subTest(state=state):
                self.assertFalse(decide(statuses=[gate(state)])[0])

    def test_missing_gate_runs(self):
        self.assertFalse(decide(statuses=[])[0])
        self.assertFalse(decide(statuses=[gate("success", context="ci / gate (push)")])[0])
        self.assertFalse(decide(statuses=[gate("success", context="ci / gatekeeper (pull_request)")])[0])

    def test_newest_gate_row_counts(self):
        self.assertFalse(decide(statuses=[gate("success", 1), gate("failure", 2)])[0])
        self.assertTrue(decide(statuses=[gate("pending", 1), gate("success", 2)])[0])

    def test_missing_pr_number_runs(self):
        for subject in ("Direct push to main", "Mentions (#60) in the middle of the subject", "Issue #60"):
            with self.subTest(subject=subject):
                tested, reason = decide(subject=subject)
                self.assertFalse(tested)
                self.assertIn("names no pull request", reason)

    def test_pr_not_merged_as_this_commit_runs(self):
        self.assertFalse(decide(pull_data=pull(merged=False))[0])
        self.assertFalse(decide(pull_data=pull(merge_commit_sha="c" * 40))[0])
        self.assertFalse(decide(pull_data=pull(head={"sha": ""}))[0])
        self.assertFalse(decide(pull_data=pull(head=None))[0])

    def test_empty_head_runs_even_when_everything_else_agrees(self):
        tested, reason = ptt.decide(PUSHED, SUBJECT, lambda sha: "t1", lambda n: pull(head={"sha": ""}),
                                    lambda n: "", lambda sha: [gate("success")])
        self.assertFalse(tested)
        self.assertIn("no head commit", reason)

    def test_head_ref_that_moved_runs(self):
        self.assertFalse(decide(head_ref="c" * 40)[0])

    def test_api_failure_runs(self):
        def boom(*_):
            raise OSError("connection refused")

        for kwargs in ({"fetch_pull": boom}, {"fetch_head": boom}, {"statuses_of": boom}, {"tree_of": boom}):
            with self.subTest(failing=next(iter(kwargs))):
                args = {"tree_of": lambda sha: "t1", "fetch_pull": lambda n: pull(), "fetch_head": lambda n: HEAD,
                        "statuses_of": lambda sha: [gate("success")]}
                args.update(kwargs)
                tested, reason = ptt.decide(PUSHED, SUBJECT, **args)
                self.assertFalse(tested)
                self.assertIn("could not establish", reason)

    def test_git_failure_runs(self):
        def git_fails(_):
            raise subprocess.CalledProcessError(128, ["git"])

        self.assertFalse(ptt.decide(PUSHED, SUBJECT, git_fails, lambda n: pull(), lambda n: HEAD,
                                    lambda sha: [gate("success")])[0])


class PrNumber(unittest.TestCase):
    def test_squash_subject(self):
        self.assertEqual(ptt.pr_number("Title (#54)"), 54)
        self.assertEqual(ptt.pr_number("Title (#7) (#54)"), 54)
        self.assertIsNone(ptt.pr_number("Title (#54) more"))
        self.assertIsNone(ptt.pr_number("Title #54"))


class Main(unittest.TestCase):
    def run_main(self, argv, env):
        with tempfile.NamedTemporaryFile("r", suffix=".out") as out, \
                mock.patch.dict(os.environ, {**env, "GITHUB_OUTPUT": out.name}, clear=False), \
                redirect_stdout(io.StringIO()) as printed:
            code = ptt.main(argv)
            return code, open(out.name, encoding="utf-8").read(), printed.getvalue()

    def test_missing_environment_answers_false_and_exits_zero(self):
        code, output, printed = self.run_main([PUSHED], {"GITHUB_SERVER_URL": "", "GITHUB_REPOSITORY": ""})
        self.assertEqual((code, output), (0, "tested=false\n"))
        self.assertIn("run every job", printed)

    def test_short_commit_answers_false(self):
        code, output, _ = self.run_main(["abc123"], {"GITHUB_SERVER_URL": "https://forge.example", "GITHUB_REPOSITORY": "o/r"})
        self.assertEqual((code, output), (0, "tested=false\n"))

    def test_true_is_written_when_decide_says_so(self):
        with mock.patch.object(ptt, "git", return_value=SUBJECT), \
                mock.patch.object(ptt, "decide", return_value=(True, "same tree")):
            code, output, printed = self.run_main([PUSHED], {"GITHUB_SERVER_URL": "https://forge.example",
                                                             "GITHUB_REPOSITORY": "o/r"})
        self.assertEqual((code, output), (0, "tested=true\n"))
        self.assertIn("skip the Mac", printed)


if __name__ == "__main__":
    unittest.main()
