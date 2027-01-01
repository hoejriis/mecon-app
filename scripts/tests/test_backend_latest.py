"""The ref the advisory Backend latest workflow tests: the newest release tag, or ci.yml's pin."""

import contextlib
import io
import os
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "..", "ci"))
import backend_latest as bl  # noqa: E402

COMMIT = "6c44c55bd777fa8737913e1c786c0c84158393e0"
CI = f"""
  reader-journey:
    env:
      # The public mecon-backend commit whose facade and contract the journey runs against.
      MECON_BACKEND_REF: {COMMIT}  # v0.9.35
"""
ROOT = os.path.join(os.path.dirname(__file__), "..", "..")


class Resolve(unittest.TestCase):
    def test_newest_release_is_fetched_by_its_tag(self):
        ref, label = bl.resolve("newest-release", "repo", CI, newest=lambda repo: "v0.322.80")
        self.assertEqual((ref, label), ("refs/tags/v0.322.80", "v0.322.80 (newest release)"))

    def test_pinned_is_the_commit_with_its_tag(self):
        self.assertEqual(bl.resolve("pinned", "repo", CI), (COMMIT, "v0.9.35 pinned"))

    def test_pinned_without_a_comment_still_resolves(self):
        self.assertEqual(bl.resolve("pinned", "repo", CI.replace("  # v0.9.35", "")), (COMMIT, "pinned"))

    def test_no_pin_or_two_different_pins_is_an_error(self):
        other = CI.replace(COMMIT, "a" * 40)
        for text in ("jobs: {}", CI + other):
            with self.subTest(text=text[:10]), self.assertRaises(bl.ContractError):
                bl.resolve("pinned", "repo", text)

    def test_a_short_pin_is_not_accepted(self):
        with self.assertRaises(bl.ContractError):
            bl.resolve("pinned", "repo", CI.replace(COMMIT, COMMIT[:12]))

    def test_unknown_target_is_an_error(self):
        with self.assertRaises(bl.ContractError):
            bl.resolve("main", "repo", CI)

    def test_a_comment_on_the_next_line_is_not_the_tag(self):
        text = CI.replace("  # v0.9.35", "") + "      # The next step checks it out\n"
        self.assertEqual(bl.resolve("pinned", "repo", text), (COMMIT, "pinned"))


class Main(unittest.TestCase):
    """main() prints the two keys the workflow reads from $GITHUB_OUTPUT, or fails."""

    def run_main(self, argv, **patches):
        out, err = io.StringIO(), io.StringIO()
        with mock.patch.multiple(bl, **patches) if patches else contextlib.nullcontext(), \
                contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = bl.main(argv)
        return code, out.getvalue(), err.getvalue()

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.ci = os.path.join(tmp.name, "ci.yml")
        with open(self.ci, "w", encoding="utf-8") as f:
            f.write(CI)

    def test_newest_release_prints_ref_and_label(self):
        code, out, _ = self.run_main(["newest-release", "repo", self.ci], newest_tag=lambda repo: "v0.9.70")
        self.assertEqual(code, 0)
        self.assertEqual(out.splitlines(), ["ref=refs/tags/v0.9.70", "label=v0.9.70 (newest release)"])

    def test_pinned_prints_ref_and_label(self):
        code, out, _ = self.run_main(["pinned", "repo", self.ci])
        self.assertEqual((code, out.splitlines()), (0, [f"ref={COMMIT}", "label=v0.9.35 pinned"]))

    def test_no_release_tag_fails_with_nothing_on_stdout(self):
        def none(repo):
            raise bl.ContractError("repo has no release tag")
        code, out, err = self.run_main(["newest-release", "repo", self.ci], newest_tag=none)
        self.assertEqual((code, out), (1, ""))
        self.assertIn("::error", err)

    def test_wrong_arguments_and_a_missing_ci_yml_fail(self):
        self.assertEqual(self.run_main(["pinned"])[0], 2)
        self.assertEqual(self.run_main(["pinned", "repo", self.ci + ".missing"])[0], 1)

    def test_the_real_ci_yml_has_one_pin(self):
        with open(os.path.join(ROOT, ".github", "workflows", "ci.yml"), encoding="utf-8") as f:
            commit, _ = bl.pinned(f.read())
        self.assertRegex(commit, r"^[0-9a-f]{40}$")


class Workflow(unittest.TestCase):
    """backend-latest.yml gates nothing: it runs on a schedule or by hand, never on a pull request or push."""

    def test_triggers(self):
        with open(os.path.join(ROOT, ".github", "workflows", "backend-latest.yml"), encoding="utf-8") as f:
            lines = [line.rstrip("\n") for line in f if line.strip() and not line.lstrip().startswith("#")]
        on = lines[lines.index("on:") + 1:]
        keys = [line.strip() for line in on[:next(i for i, line in enumerate(on) if not line.startswith(" "))]
                if not line.startswith("    ")]
        self.assertEqual(keys, ["schedule:", "workflow_dispatch:"])

    def test_both_targets_run_without_stopping_each_other(self):
        with open(os.path.join(ROOT, ".github", "workflows", "backend-latest.yml"), encoding="utf-8") as f:
            text = f.read()
        self.assertIn("target: [newest-release, pinned]", text)
        self.assertIn("fail-fast: false", text)


if __name__ == "__main__":
    unittest.main()
