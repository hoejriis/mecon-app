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


SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "ci", "testflight_gate.py")


class Repo:
    """A throwaway repository: one commit on main holding PROJECT, one on a side branch."""

    def __enter__(self):
        self._tmp = tempfile.TemporaryDirectory()
        d = self.path = self._tmp.name
        with open(os.path.join(d, "project.yml"), "w", encoding="utf-8") as f:
            f.write(PROJECT)
        self.git("init", "-q", "-b", "main")
        self.git("add", "project.yml")
        self.commit("one")
        self.merged = self.git("rev-parse", "HEAD")
        self.git("switch", "-q", "-c", "side")
        self.commit("side")
        self.side = self.git("rev-parse", "HEAD")
        self._cwd = os.getcwd()
        os.chdir(d)
        return self

    def __exit__(self, *exc):
        os.chdir(self._cwd)
        self._tmp.cleanup()

    def git(self, *a):
        return subprocess.run(["git", "-C", self.path, *a], check=True, capture_output=True, text=True).stdout.strip()

    def commit(self, msg):
        self.git("-c", "user.name=t", "-c", "user.email=t@example.test", "commit", "-q", "--allow-empty", "-m", msg)

    def run_gate(self, ref, commit, main="main"):
        return subprocess.run([sys.executable, SCRIPT, ref, commit, "--main", main],
                              cwd=self.path, capture_output=True, text=True)


class OnMain(unittest.TestCase):
    """The ancestry check against a real repository."""

    def test_ancestry(self):
        with Repo() as r:
            self.assertTrue(gate.on_main(r.merged, "main"))
            self.assertFalse(gate.on_main(r.side, "main"))

    def test_a_git_error_is_a_refusal(self):
        # git exits 128, not 1, for a missing main ref or an unknown commit.
        with Repo() as r:
            self.assertFalse(gate.on_main(r.merged, "origin/main"))
            self.assertFalse(gate.on_main("c" * 40, "main"))


class Script(unittest.TestCase):
    """The exit code is what stops the workflow before it reads a secret."""

    def test_a_tag_on_main_exits_0_and_prints_the_version(self):
        with Repo() as r:
            p = r.run_gate("refs/tags/v0.1.0", r.merged)
            self.assertEqual((p.returncode, p.stdout.strip()), (0, "0.1.0"), p.stdout + p.stderr)

    def test_every_refusal_exits_1_with_an_error_line(self):
        with Repo() as r:
            for ref, commit, main in (("refs/heads/main", r.merged, "main"),
                                      ("refs/tags/v0.2.0", r.merged, "main"),
                                      ("refs/tags/v0.1.0", r.side, "main"),
                                      ("refs/tags/v0.1.0", r.merged, "origin/main")):
                p = r.run_gate(ref, commit, main)
                self.assertEqual(p.returncode, 1, (ref, main, p.stdout, p.stderr))
                lines = p.stdout.splitlines()
                self.assertEqual(len(lines), 1, (ref, main, p.stdout))
                self.assertTrue(lines[0].startswith("::error title=TestFlight gate::"), (ref, main, p.stdout))


if __name__ == "__main__":
    unittest.main()
