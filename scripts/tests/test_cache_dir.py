"""ci/cache-dir.sh: kept build directories per workflow, job and scope; fork pull requests never touch them."""

import os
import subprocess
import tempfile
import time
import unittest

SCRIPT = os.path.join(os.path.dirname(__file__), "..", "..", "ci", "cache-dir.sh")


class CacheDir(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.home = os.path.join(self.tmp.name, "home")
        self.runner_temp = os.path.join(self.tmp.name, "runner-temp")
        os.makedirs(self.home)
        os.makedirs(self.runner_temp)

    def tearDown(self):
        self.tmp.cleanup()

    def run_script(self, *args, **env):
        base = {"PATH": os.environ.get("PATH", ""), "HOME": self.home, "GITHUB_WORKFLOW": "ci",
                "GITHUB_JOB": "app-tests", "GITHUB_EVENT_NAME": "push"}
        base.update(env)
        return subprocess.run(["sh", SCRIPT, *args], env=base, capture_output=True, text=True, timeout=60)

    def out(self, *args, **env):
        r = self.run_script(*args, **env)
        self.assertEqual(r.returncode, 0, r.stderr)
        return r.stdout.strip()

    def test_kept_directory_is_under_home_and_exists(self):
        d = self.out("derived-data")
        self.assertTrue(d.startswith(os.path.join(self.home, ".cache", "mecon-app-ci") + "/"), d)
        self.assertTrue(d.endswith("/derived-data"))
        self.assertTrue(os.path.isdir(d))

    def test_pull_request_and_main_runs_use_different_directories(self):
        pr = self.out("reader", GITHUB_EVENT_NAME="pull_request")
        main = self.out("reader", GITHUB_EVENT_NAME="push")
        self.assertNotEqual(pr, main)
        self.assertIn("-pr-", pr)
        self.assertIn("-main-", main)

    def test_jobs_differ_unless_they_share_a_cache_job(self):
        a = self.out("reader", GITHUB_JOB="reader-journey")
        b = self.out("reader", GITHUB_JOB="reader-discovery-journey")
        self.assertNotEqual(a, b)
        shared_a = self.out("reader", GITHUB_JOB="reader-journey", CACHE_JOB="reader-journeys")
        shared_b = self.out("reader", GITHUB_JOB="reader-discovery-journey", CACHE_JOB="reader-journeys")
        self.assertEqual(shared_a, shared_b)

    def test_fork_pull_request_uses_the_job_temp_directory_only(self):
        d = self.out("derived-data", GITHUB_EVENT_NAME="pull_request", CI_FORK_PR="true",
                     RUNNER_TEMP=self.runner_temp)
        self.assertTrue(d.startswith(self.runner_temp + "/"), d)
        self.assertTrue(os.path.isdir(d))
        self.assertFalse(os.path.exists(os.path.join(self.home, ".cache")), "a fork run touched the kept cache")

    def test_fork_pull_request_without_runner_temp_fails(self):
        r = self.run_script("derived-data", GITHUB_EVENT_NAME="pull_request", CI_FORK_PR="true")
        self.assertEqual(r.returncode, 1)
        self.assertEqual(r.stdout, "")
        self.assertIn("without RUNNER_TEMP", r.stderr)
        self.assertFalse(os.path.exists(os.path.join(self.home, ".cache")))

    def test_only_the_exact_value_true_marks_a_fork(self):
        for value in ("false", "", "1", "True"):
            d = self.out("reader", GITHUB_EVENT_NAME="pull_request", CI_FORK_PR=value, RUNNER_TEMP=self.runner_temp)
            self.assertTrue(d.startswith(self.home + "/"), (value, d))

    def test_invalid_purposes_are_refused(self):
        for bad in ("..", ".", "-x", "a/b", "a b"):
            r = self.run_script(bad)
            self.assertEqual(r.returncode, 2, bad)
            r = self.run_script(bad, CI_FORK_PR="true", RUNNER_TEMP=self.runner_temp)
            self.assertEqual(r.returncode, 2, bad)

    def test_stale_directories_are_removed_and_fresh_ones_kept(self):
        root = os.path.join(self.home, ".cache", "mecon-app-ci")
        stale = os.path.join(root, "old-job")
        fresh = os.path.join(root, "recent-job")
        os.makedirs(stale)
        os.makedirs(fresh)
        eight_days_ago = time.time() - 8 * 24 * 3600
        os.utime(stale, (eight_days_ago, eight_days_ago))
        self.out("reader")
        self.assertFalse(os.path.exists(stale))
        self.assertTrue(os.path.exists(fresh))


if __name__ == "__main__":
    unittest.main()
