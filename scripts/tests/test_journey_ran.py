"""ci/backend-journey/require-tests.sh: a journey that ran no test, or not all of them, is not green."""

import os
import re
import subprocess
import tempfile
import unittest

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..")
SCRIPT = os.path.join(ROOT, "ci", "backend-journey", "require-tests.sh")


def require(log, count):
    with tempfile.NamedTemporaryFile("w", suffix=".log", encoding="utf-8") as f:
        f.write(log)
        f.flush()
        r = subprocess.run([SCRIPT, f.name, count], capture_output=True, text=True)
    return r.returncode, r.stderr


class JourneyRan(unittest.TestCase):
    def test_the_full_count_passes(self):
        self.assertEqual(require("✔ Test run with 11 tests in 1 suite passed after 27.4 seconds.\n", "11")[0], 0)

    def test_no_test_run_fails(self):
        for log in ("", "✔ Test run with 0 tests in 0 suites passed after 0.001 seconds.\n",
                    "✔ Test run with 0 tests in 1 suite passed after 0.001 seconds.\n"):
            code, err = require(log, "11")
            self.assertEqual(code, 1, log)
            self.assertIn("expected 11 tests", err)

    def test_a_skipped_suite_or_test_fails(self):
        """As Swift Testing 6.2.4 prints it: the skipped tests are in the count of the run that passed."""
        run = "✔ Test run with 2 tests in 1 suite passed after 0.001 seconds.\n"
        why = "\"set MECON_READER_JOURNEY_URL to run against a Backend\"\n"
        suite = f"➜ Suite BackendJourneyTests skipped: {why}"
        test = f"➜ Test \"a send is accepted once\" skipped: {why}"
        for log in (suite + test + run, suite + run, test + run, "➜ Test plain() skipped.\n" + run):
            code, err = require(log, "2")
            self.assertEqual(code, 1, log)
            self.assertIn("skipped", err)
        self.assertEqual(require("✔ Test \"a late frame is skipped\" passed after 1 seconds.\n" + run, "2")[0], 0)

    def test_another_count_or_a_failure_fails(self):
        for log in ("✔ Test run with 10 tests in 1 suite passed after 1 seconds.\n",
                    "✔ Test run with 111 tests in 1 suite passed after 1 seconds.\n",
                    "✘ Test run with 11 tests in 1 suite failed after 1 seconds with 1 issue.\n"):
            self.assertEqual(require(log, "11")[0], 1, log)

    def test_zero_cannot_be_asked_for(self):
        self.assertEqual(require("✔ Test run with 0 tests in 1 suite passed after 0.001 seconds.\n", "0")[0], 2)

    def test_both_journeys_are_held_to_the_tests_their_suites_hold(self):
        """The counts asked for are those of the suites' sources, so a journey cannot be lost without a change here."""
        tests = os.path.join(ROOT, "MECONReaderAPI", "Tests", "MECONReaderAPITests")
        for asks, suite in ((("ci", "backend-journey", "run.sh"), "BackendJourneyTests.swift"),
                            ((".github", "workflows", "ci.yml"), os.path.join("EndpointDiscovery", "EndpointDiscoveryJourneyTests.swift"))):
            with open(os.path.join(ROOT, *asks), encoding="utf-8") as f:
                counts = re.findall(r"require-tests\.sh\"? \S+ (\d+)", f.read())
            with open(os.path.join(tests, suite), encoding="utf-8") as f:
                self.assertEqual(counts, [str(len(re.findall(r"^ *@Test\b", f.read(), re.MULTILINE)))], suite)


if __name__ == "__main__":
    unittest.main()
