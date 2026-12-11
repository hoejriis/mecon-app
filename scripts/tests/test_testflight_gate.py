"""The TestFlight gate: only a vX.Y.Z tag on main whose version matches project.yml is built."""

import os
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "..", "ci"))
import testflight_gate as gate  # noqa: E402

PROJECT = """
targets:
  MC1:
    settings:
      base:
        MARKETING_VERSION: 0.1.0
        CURRENT_PROJECT_VERSION: 1
  MC1Widgets:
    settings:
      base:
        MARKETING_VERSION: "0.1.0"
"""


def yes(_):
    return True


def no(_):
    return False


class Gate(unittest.TestCase):
    def test_a_matching_tag_on_main_is_built(self):
        self.assertEqual(gate.check("refs/tags/v0.1.0", "a" * 40, PROJECT, yes), ("0.1.0", None))

    def test_a_branch_or_other_tag_is_refused(self):
        for ref in ("refs/heads/main", "refs/tags/v0.1", "refs/tags/v0.1.0-rc1", "refs/tags/x0.1.0", "refs/pull/3/merge"):
            version, reason = gate.check(ref, "a" * 40, PROJECT, yes)
            self.assertIsNone(version, ref)
            self.assertIn("not a release tag", reason)

    def test_a_version_mismatch_in_any_target_is_refused(self):
        version, reason = gate.check("refs/tags/v0.1.1", "a" * 40, PROJECT, yes)
        self.assertIsNone(version)
        self.assertIn("MARKETING_VERSION is 0.1.0", reason)
        mixed = PROJECT.replace('"0.1.0"', "1.8.0")
        version, reason = gate.check("refs/tags/v0.1.0", "a" * 40, mixed, yes)
        self.assertIsNone(version)
        self.assertIn("1.8.0", reason)

    def test_a_project_without_a_version_is_refused(self):
        self.assertIsNone(gate.check("refs/tags/v0.1.0", "a" * 40, "targets: {}\n", yes)[0])

    def test_a_commit_not_on_main_is_refused(self):
        version, reason = gate.check("refs/tags/v0.1.0", "b" * 40, PROJECT, no)
        self.assertIsNone(version)
        self.assertIn("not on main", reason)


class OnMain(unittest.TestCase):
    """The ancestry check against a real repository: a merged commit passes, a side branch does not."""

    def test_ancestry(self):
        with tempfile.TemporaryDirectory() as d:
            def git(*a):
                return subprocess.run(["git", "-C", d, *a], check=True, capture_output=True, text=True).stdout.strip()
            git("init", "-q", "-b", "main")
            git("-c", "user.name=t", "-c", "user.email=t@example.test", "commit", "-q", "--allow-empty", "-m", "one")
            merged = git("rev-parse", "HEAD")
            git("switch", "-q", "-c", "side")
            git("-c", "user.name=t", "-c", "user.email=t@example.test", "commit", "-q", "--allow-empty", "-m", "side")
            side = git("rev-parse", "HEAD")
            cwd = os.getcwd()
            os.chdir(d)
            try:
                self.assertTrue(gate.on_main(merged, "main"))
                self.assertFalse(gate.on_main(side, "main"))
            finally:
                os.chdir(cwd)


if __name__ == "__main__":
    unittest.main()
