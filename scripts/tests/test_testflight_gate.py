"""The TestFlight gate: only a vX.Y.Z tag on main whose version matches project.yml is built."""

import json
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


def status(id_, context, state):
    return {"id": id_, "context": context, "status": state}


PASSED = [status(7, "ci / gate (push)", "success")]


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

    def run_gate(self, ref, commit, main="main", statuses=None):
        """Run the script; `statuses` is the commit status list the API would return."""
        path = os.path.join(self.path, "statuses.json")
        with open(path, "w", encoding="utf-8") as f:
            json.dump(PASSED if statuses is None else statuses, f)
        return subprocess.run([sys.executable, SCRIPT, ref, commit, "--main", main, "--statuses-file", path],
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


class GateStatus(unittest.TestCase):
    """The commit must carry a successful `ci / gate` status; fixtures stand in for the API."""

    def test_a_successful_gate_passes(self):
        self.assertIsNone(gate.gate_status([status(5, "ci / gate (pull_request)", "success")]))

    def test_the_newest_row_per_context_wins_over_old_pending_rows(self):
        rows = [status(9, "ci / gate (push)", "success"),
                status(3, "ci / gate (push)", "pending"),
                status(1, "ci / gate (push)", "pending")]
        self.assertIsNone(gate.gate_status(rows))
        self.assertIsNone(gate.gate_status(list(reversed(rows))))

    def test_a_later_failure_after_a_success_refuses(self):
        rows = [status(4, "ci / gate (push)", "success"), status(8, "ci / gate (push)", "failure")]
        self.assertIn("ci / gate (push) is failure", gate.gate_status(rows))

    def test_a_pending_gate_refuses(self):
        self.assertIn("pending", gate.gate_status([status(2, "ci / gate (push)", "pending")]))

    def test_no_gate_status_refuses_even_if_other_checks_passed(self):
        rows = [status(1, "ci / linting (push)", "success"), status(2, "ci / app-tests (push)", "success"),
                status(3, "build / gate (push)", "success")]
        self.assertIn("no `ci / gate`", gate.gate_status(rows))
        self.assertIn("no `ci / gate`", gate.gate_status([]))

    def test_only_the_exact_gate_contexts_count(self):
        rows = [status(1, "ci / gatekeeper (push)", "success"), status(2, "ci / gate-skip (push)", "success"),
                status(3, "ci / gate (schedule)", "success"), status(4, "ci / gate (push) extra", "success")]
        self.assertIn("no `ci / gate`", gate.gate_status(rows))
        rows.append(status(5, "ci / gate (push)", "failure"))
        self.assertIn("ci / gate (push) is failure", gate.gate_status(rows))

    def test_every_gate_context_must_pass(self):
        rows = [status(1, "ci / gate (pull_request)", "success"), status(2, "ci / gate (push)", "error")]
        self.assertIn("ci / gate (push) is error", gate.gate_status(rows))

    def test_a_github_style_state_field_is_read_too(self):
        self.assertIsNone(gate.gate_status([{"id": 1, "context": "ci / gate (push)", "state": "success"}]))

    def test_check_refuses_when_the_gate_fails_and_names_why(self):
        version, reason = gate.check("refs/tags/v0.1.0", "a" * 40, PROJECT, yes, lambda: "ci / gate (push) is failure")
        self.assertIsNone(version)
        self.assertIn("did not pass CI", reason)
        self.assertEqual(gate.check("refs/tags/v0.1.0", "a" * 40, PROJECT, yes, lambda: None), ("0.1.0", None))


class FetchStatuses(unittest.TestCase):
    """Paging reads until an empty page and refuses a read it would have to truncate."""

    @staticmethod
    def opener(pages):
        import io
        calls = []

        def open_(url, timeout):
            calls.append(url)
            page = int(url.rsplit("page=", 1)[1])
            body = pages[page - 1] if page <= len(pages) else []
            return io.BytesIO(json.dumps(body).encode())
        return open_, calls

    def test_a_short_page_does_not_end_the_read(self):
        # A server capping pages at 30 returns short pages; the failing gate on page 2 must be read.
        pages = [[status(i, "ci / linting (push)", "success") for i in range(100, 70, -1)],
                 [status(60, "ci / gate (push)", "failure")]]
        open_, calls = self.opener(pages)
        rows = gate.fetch_statuses("https://forge.example", "o/r", "a" * 40, opener=open_)
        self.assertEqual(len(rows), 31)
        self.assertEqual(len(calls), 3)
        self.assertIn("failure", gate.gate_status(rows))

    def test_too_many_pages_refuse(self):
        pages = [[status(i, "ci / gate (push)", "success")] for i in range(gate.MAX_PAGES + 1)]
        open_, _ = self.opener(pages)
        with self.assertRaises(ValueError):
            gate.fetch_statuses("https://forge.example", "o/r", "a" * 40, opener=open_)

    def test_a_non_list_body_refuses(self):
        open_, _ = self.opener([{"message": "not found"}])
        with self.assertRaises(ValueError):
            gate.fetch_statuses("https://forge.example", "o/r", "a" * 40, opener=open_)


class Script(unittest.TestCase):
    """The exit code is what stops the workflow before it reads a secret."""

    def test_a_tag_on_main_exits_0_and_prints_the_version(self):
        with Repo() as r:
            p = r.run_gate("refs/tags/v0.1.0", r.merged)
            self.assertEqual((p.returncode, p.stdout.strip()), (0, "0.1.0"), p.stdout + p.stderr)

    def test_a_missing_or_failed_gate_exits_1(self):
        with Repo() as r:
            for statuses in ([], [status(1, "ci / gate (push)", "pending")], [status(2, "ci / gate (push)", "failure")]):
                p = r.run_gate("refs/tags/v0.1.0", r.merged, statuses=statuses)
                self.assertEqual(p.returncode, 1, (statuses, p.stdout, p.stderr))
                self.assertIn("did not pass CI", p.stdout)

    def test_unreadable_statuses_refuse(self):
        with Repo() as r:
            env = {k: v for k, v in os.environ.items() if k not in ("GITHUB_SERVER_URL", "GITHUB_REPOSITORY")}
            p = subprocess.run([sys.executable, SCRIPT, "refs/tags/v0.1.0", r.merged, "--main", "main"],
                               cwd=r.path, capture_output=True, text=True, env=env)
            self.assertEqual(p.returncode, 1, p.stdout + p.stderr)
            self.assertIn("did not pass CI", p.stdout)
            env["GITHUB_SERVER_URL"], env["GITHUB_REPOSITORY"] = "http://127.0.0.1:1", "x/y"
            p = subprocess.run([sys.executable, SCRIPT, "refs/tags/v0.1.0", r.merged, "--main", "main"],
                               cwd=r.path, capture_output=True, text=True, env=env)
            self.assertEqual(p.returncode, 1, p.stdout + p.stderr)
            self.assertIn("could not be read", p.stdout)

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
