"""scripts/retry_failed_tests.py: failed tests run once more, and only a real pass clears the run.

The logs and event streams below are written after Swift Testing's console output and its
documented JSON event stream; `swift` is a fake that records its arguments.
"""

import json
import os
import re
import subprocess
import sys
import tempfile
import textwrap
import unittest

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
SCRIPT = os.path.join(ROOT, "scripts", "retry_failed_tests.py")

FAKE_SWIFT = f"""#!{sys.executable}
import json, os, sys, time
here = os.path.dirname(os.path.abspath(__file__))
if sys.argv[1] == "build":
    sys.exit(0)
calls = os.path.join(here, "calls.jsonl")
number = len(open(calls).readlines()) if os.path.exists(calls) else 0
open(calls, "a").write(json.dumps(sys.argv[1:]) + "\\n")
run = json.load(open(os.path.join(here, "plan.json")))[number]
if run["events"] is not None:
    open(sys.argv[sys.argv.index("--event-stream-output-path") + 1], "w").write(run["events"])
sys.stdout.write(run["log"])
sys.stdout.flush()
time.sleep(run.get("sleep", 0))
sys.exit(run["status"])
"""

SLOW = ("MeshCoreTests.FrameTests/dropsAFrame()/FrameTests.swift:40:6", "dropsAFrame()", "drops a frame")
SLOW_FILTER = r"^MeshCoreTests\.FrameTests/dropsAFrame\(\)/FrameTests\.swift:40:6$"
TIMED_OUT = "Time limit was exceeded: 60.000 seconds"


def numbered(n):
    return (f"MeshCoreTests.Many/case{n}()/Many.swift:{n}:6", f"case{n}()", None)


def stream(ran=(), failed=(), skipped=(), ended=True):
    """An event stream: `ran` tests start and end, those in `failed` record an issue."""
    records = []

    def event(kind, test=None, **more):
        if test:
            more["testID"] = test[0]
        records.append({"version": 0, "kind": "event", "payload": {"kind": kind, **more}})

    for test_id, name, display in (*ran, *skipped):
        payload = {"kind": "function", "id": test_id, "name": name}
        if display:
            payload["displayName"] = display
        records.append({"version": 0, "kind": "test", "payload": payload})
    event("runStarted")
    for test in skipped:
        event("testSkipped", test)
    for test in ran:
        event("testStarted", test)
        if test in failed:
            event("issueRecorded", test, issue={"isKnown": False})
        event("testEnded", test)
    if ended:
        event("runEnded")
    return "".join(json.dumps(r) + "\n" for r in records)


def console(ran=(), failed=()):
    lines = ["◇ Test run started."]
    for test_id, name, display in ran:
        label = f'"{display}"' if display else name
        if (test_id, name, display) in failed:
            lines.append(f"✘ Test {label} recorded an issue at FrameTests.swift:42:5: {TIMED_OUT}")
            lines.append(f"✘ Test {label} failed after 60.000 seconds with 1 issue.")
        else:
            lines.append(f"✔ Test {label} passed after 0.001 seconds.")
    mark, verdict = ("✘", "failed") if failed else ("✔", "passed")
    lines.append(f"{mark} Test run with {len(ran)} tests in 1 suite {verdict} after 1.000 seconds.")
    return "\n".join(lines) + "\n"


def run_of(ran=(), failed=(), status=None):
    return {"log": console(ran, failed), "events": stream(ran, failed),
            "status": (1 if failed else 0) if status is None else status}


FIRST = run_of(ran=[SLOW, numbered(1)], failed=[SLOW])
PASS = run_of(ran=[SLOW])
BUILD_FAILURE = {"log": "error: emit-module command failed\nFoo.swift:3:1: error: cannot find 'x' in scope\n"
                        "error: fatalError\n", "events": None, "status": 1}
CRASH = {"log": "◇ Test run started.\n◇ Test dropsAFrame() started.\n"
                "error: Exited with unexpected signal code 11\n",
         "events": stream(ran=[SLOW], ended=False), "status": 1}


class Base(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = tmp.name
        path = os.path.join(self.tmp, "swift")
        with open(path, "w", encoding="utf-8") as f:
            f.write(FAKE_SWIFT)
        os.chmod(path, 0o755)
        self.summary = os.path.join(self.tmp, "summary.md")
        self.retried = os.path.join(self.tmp, "retried-tests-7-spm-tests-2.txt")

    def plan(self, *runs):
        with open(os.path.join(self.tmp, "plan.json"), "w", encoding="utf-8") as f:
            json.dump(runs, f)

    def execute(self, args, **more):
        env = {**os.environ, "PATH": self.tmp + os.pathsep + os.environ["PATH"],
               "GITHUB_STEP_SUMMARY": self.summary, "RUNNER_TEMP": self.tmp,
               "MESHCORE_SCRATCH": self.tmp, "SERVICES_SCRATCH": self.tmp,
               "MC1_RETRIED_TESTS_FILE": "",
               "GITHUB_RUN_ID": "7", "GITHUB_JOB": "spm-tests", "GITHUB_RUN_ATTEMPT": "2", **more}
        return subprocess.run(args, cwd=ROOT, env=env, capture_output=True, encoding="utf-8", timeout=60)

    def retry_script(self, *options, command=("swift", "test", "--package-path", "MeshCore", "--skip-build")):
        return self.execute([sys.executable, SCRIPT, "run", *options, "--", *command])

    def calls(self):
        with open(os.path.join(self.tmp, "calls.jsonl"), encoding="utf-8") as f:
            return [json.loads(line) for line in f]

    def filters(self, call):
        return [call[i + 1] for i, argument in enumerate(call) if argument == "--filter"]

    def assert_red_without_a_second_run(self, r, reason, status=1):
        self.assertEqual(r.returncode, status, r.stdout + r.stderr)
        self.assertEqual(len(self.calls()), 1)
        self.assertIn(reason, r.stdout)
        self.assertIn("===== Failed tests =====", r.stdout)
        self.assertNotIn("::warning title=Passed", r.stdout)
        self.assertFalse(os.path.exists(self.summary))
        self.assertFalse(os.path.exists(self.retried))

    def assert_red_after_the_second_run(self, r, reason):
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertEqual(len(self.calls()), 2)
        self.assertIn(reason, r.stdout)
        self.assertNotIn("::warning title=Passed", r.stdout)
        self.assertFalse(os.path.exists(self.summary))
        self.assertFalse(os.path.exists(self.retried))


class Retry(Base):
    def test_a_timed_out_test_that_passes_alone_is_green_and_reported(self):
        self.plan(FIRST, PASS)
        r = self.retry_script()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        first, second = self.calls()
        self.assertEqual(self.filters(first), [])
        self.assertEqual(self.filters(second), [SLOW_FILTER])
        self.assertEqual(second[:5], ["test", "--package-path", "MeshCore", "--skip-build", "--no-parallel"])
        self.assertRegex(SLOW[0], SLOW_FILTER)
        name = f"{SLOW[0]} (drops a frame)"
        self.assertIn(f"::warning title=Passed on a second run::{name}\n", r.stdout)
        with open(self.summary, encoding="utf-8") as f:
            text = f.read()
        self.assertIn("Tests that passed only on a second run (each needs a flake Issue)", text)
        self.assertIn(f"- `{name}`", text)
        with open(self.retried, encoding="utf-8") as f:
            self.assertEqual(f.read(), f"- `swift test --package-path MeshCore --skip-build`: `{name}`\n")

    def test_the_list_of_retried_tests_is_appended_to_the_file_the_environment_names(self):
        other = os.path.join(self.tmp, "other.txt")
        with open(other, "w", encoding="utf-8") as f:
            f.write("earlier step\n")
        self.plan(FIRST, PASS)
        r = self.execute([sys.executable, SCRIPT, "run", "--", "swift", "test"], MC1_RETRIED_TESTS_FILE=other)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        with open(other, encoding="utf-8") as f:
            self.assertEqual(f.read(), f"earlier step\n- `swift test`: `{SLOW[0]} (drops a frame)`\n")
        self.assertFalse(os.path.exists(self.retried))

    def test_without_a_runner_temp_no_list_is_written(self):
        self.plan(FIRST, PASS)
        r = self.execute([sys.executable, SCRIPT, "run", "--", "swift", "test"], RUNNER_TEMP="")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertFalse(os.path.exists(self.retried))

    def test_the_first_commands_filter_does_not_widen_the_second_run(self):
        self.plan(FIRST, PASS)
        r = self.retry_script(command=("swift", "test", "--filter", "FrameTests", "--parallel", "--skip", "Other"))
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        second = self.calls()[1]
        self.assertEqual(self.filters(second), [SLOW_FILTER])
        self.assertNotIn("--parallel", second)
        self.assertNotIn("--skip-build", second)
        self.assertEqual(second[second.index("--skip") + 1], "Other")

    def test_five_failed_tests_are_retried(self):
        five = [numbered(n) for n in range(5)]
        self.plan(run_of(ran=five, failed=five), run_of(ran=five))
        r = self.retry_script()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(len(self.filters(self.calls()[1])), 5)

    def test_six_failed_tests_are_not_retried(self):
        six = [numbered(n) for n in range(6)]
        self.plan(run_of(ran=six, failed=six))
        r = self.retry_script()
        self.assert_red_without_a_second_run(r, "6 tests failed, more than 5")
        # Many failures at once may be a busy host: the load is printed beside the refusal.
        self.assertRegex(r.stdout, r"Host load average \(1, 5, 15 min\): [0-9.]+, [0-9.]+, [0-9.]+ on ([0-9]+|\?) CPUs\.")

    def test_a_second_failure_is_red(self):
        self.plan(FIRST, run_of(ran=[SLOW], failed=[SLOW]))
        self.assert_red_after_the_second_run(self.retry_script(), "the second run failed")

    def test_an_issue_in_a_second_run_that_exits_0_is_red(self):
        self.plan(FIRST, run_of(ran=[SLOW], failed=[SLOW], status=0))
        self.assert_red_after_the_second_run(self.retry_script(), "recorded an issue")

    def test_a_filter_that_matches_no_test_is_red(self):
        self.plan(FIRST, run_of())
        self.assert_red_after_the_second_run(self.retry_script(), "the second run ran no test")

    def test_a_second_run_of_another_test_is_red(self):
        self.plan(FIRST, run_of(ran=[numbered(1)]))
        self.assert_red_after_the_second_run(self.retry_script(), "did not run")

    def test_a_skipped_test_on_the_second_run_is_red(self):
        second = {"log": console(ran=[numbered(1)]), "events": stream(ran=[numbered(1)], skipped=[SLOW]), "status": 0}
        self.plan(FIRST, second)
        self.assert_red_after_the_second_run(self.retry_script(), "did not run")

    def test_a_test_or_case_cancelled_on_the_second_run_is_red(self):
        for kind in ("testCancelled", "testCaseCancelled"):
            with self.subTest(kind):
                if os.path.exists(os.path.join(self.tmp, "calls.jsonl")):
                    os.remove(os.path.join(self.tmp, "calls.jsonl"))
                cancel = json.dumps({"version": 0, "kind": "event", "payload": {"kind": kind, "testID": SLOW[0]}})
                self.plan(FIRST, {**PASS, "events": PASS["events"] + cancel + "\n"})
                self.assert_red_after_the_second_run(self.retry_script(), "did not run")

    def test_a_hung_second_run_is_ended_and_red(self):
        self.plan(FIRST, {**PASS, "sleep": 30})
        # `sample` and `pgrep` must not look at this machine's processes.
        for tool in ("sample", "pgrep"):
            path = os.path.join(self.tmp, tool)
            with open(path, "w", encoding="utf-8") as f:
                f.write("#!/bin/sh\nexit 0\n")
            os.chmod(path, 0o755)
        self.assert_red_after_the_second_run(self.retry_script("--timeout", "2"), "still running after")

    def test_a_build_failure_is_not_retried(self):
        self.plan(BUILD_FAILURE)
        self.assert_red_without_a_second_run(self.retry_script(), "no event stream")

    def test_a_crash_is_not_retried_and_names_the_signal_and_the_test(self):
        # As main run 470 had it: the crash is written into the middle of another line, and the suite is open too.
        suite = "MeshCoreTests.FrameTests"
        opened = [{"kind": "test", "payload": {"kind": "suite", "id": suite, "name": "FrameTests"}},
                  {"kind": "event", "payload": {"kind": "testStarted", "testID": suite}},
                  {"kind": "event", "payload": {"kind": "testStarted", "testID": SLOW[0]}}]
        events = stream(ran=[numbered(1)], skipped=[SLOW], ended=False)
        for tail in ("", '{"kind": "event", "payl'):  # the stream can stop anywhere
            with self.subTest(tail=tail):
                self.plan({"log": "◇ Test run started.\n✔ Test \"a fraerror: Process 'x' exited with unexpected signal code 11\n",
                           "events": events + "".join(json.dumps(r) + "\n" for r in opened) + tail, "status": 1})
                self.assert_red_without_a_second_run(
                    self.retry_script(), 'Failed: the test process crashed (signal 11) while running "drops a frame".')
                os.remove(os.path.join(self.tmp, "calls.jsonl"))

    def test_a_crash_between_tests_names_the_signal(self):
        self.plan(CRASH)
        self.assert_red_without_a_second_run(self.retry_script(), "Failed: the test process crashed (signal 11).")

    def test_a_run_that_stopped_names_the_test_that_was_running(self):
        started = json.dumps({"kind": "event", "payload": {"kind": "testStarted", "testID": SLOW[0]}}) + "\n"
        self.plan({"log": "◇ Test run started.\n", "events": stream(skipped=[SLOW], ended=False) + started, "status": 1})
        self.assert_red_without_a_second_run(self.retry_script(), 'crashed or hung while running "drops a frame".')

    def test_a_crash_after_a_named_failure_is_not_retried(self):
        self.plan({**FIRST, "log": FIRST["log"] + "error: Exited with unexpected signal code 5\n"})
        self.assert_red_without_a_second_run(self.retry_script(), "crashed (signal 5)")

    def test_a_signal_is_not_retried(self):
        self.plan({**FIRST, "status": 139})
        self.assert_red_without_a_second_run(self.retry_script(), "ended by a signal", status=139)

    def test_a_failed_run_that_names_no_test_is_not_retried(self):
        self.plan({**run_of(ran=[SLOW]), "status": 1})
        self.assert_red_without_a_second_run(self.retry_script(), "no failed test is named")

    def test_an_issue_outside_any_test_is_not_retried(self):
        stray = json.dumps({"version": 0, "kind": "event", "payload": {"kind": "issueRecorded", "issue": {}}})
        self.plan({**FIRST, "events": FIRST["events"] + stray + "\n"})
        self.assert_red_without_a_second_run(self.retry_script(), "outside any one test")

    def test_a_suite_level_issue_is_not_retried(self):
        suite = "MeshCoreTests.FrameTests"
        records = [{"version": 0, "kind": "test", "payload": {"kind": "suite", "id": suite, "name": "FrameTests"}},
                   {"version": 0, "kind": "event", "payload": {"kind": "issueRecorded", "testID": suite, "issue": {}}}]
        self.plan({**FIRST, "events": FIRST["events"] + "".join(json.dumps(r) + "\n" for r in records)})
        self.assert_red_without_a_second_run(self.retry_script(), "a suite-level issue cannot be retried")

    def test_a_failure_the_event_stream_does_not_name_is_not_retried(self):
        log = "✘ Test lostFailure() failed after 0.1 seconds with 1 issue.\n" + FIRST["log"]
        self.plan({**FIRST, "log": log})
        self.assert_red_without_a_second_run(self.retry_script(), "not in the event stream")

    def test_two_test_products_are_not_retried(self):
        self.plan({**FIRST, "log": FIRST["log"] * 2})
        self.assert_red_without_a_second_run(self.retry_script(), "exactly one Swift Testing run")

    def test_known_issues_and_warnings_are_not_failures(self):
        extra = "".join(json.dumps({"version": 0, "kind": "event", "payload": {
            "kind": "issueRecorded", "testID": numbered(1)[0], "issue": issue}}) + "\n"
            for issue in ({"isKnown": True}, {"isKnown": False, "severity": "warning"}))
        self.plan({**FIRST, "events": FIRST["events"] + extra}, PASS)
        r = self.retry_script()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(self.filters(self.calls()[1]), [SLOW_FILTER])

    def test_an_xctest_failure_is_retried_by_its_class_and_method(self):
        case = "-[MeshCoreTests.OldTests testOld]"
        first = run_of(status=1)
        first["log"] += f"Test Case '{case}' failed (0.1 seconds).\n"
        second = run_of()
        second["log"] += f"Test Case '{case}' passed (0.1 seconds).\nExecuted 1 test, with 0 failures\n"
        self.plan(first, second)
        r = self.retry_script()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(self.filters(self.calls()[1]), [r"^MeshCoreTests\.OldTests/testOld$"])


class CISteps(Base):
    """The watchdog steps of ci.yml, run as written with the fake swift."""

    def steps(self):
        with open(os.path.join(ROOT, ".github", "workflows", "ci.yml"), encoding="utf-8") as f:
            text = f.read()
        for name in ("Test MeshCore", "Test MC1Services"):
            block = re.search(rf"- name: {name}\n.*?run: \|\n((?:          .*\n|\n)+)", text, re.DOTALL)
            yield name, textwrap.dedent(block.group(1))

    def test_a_second_pass_clears_the_step_and_a_second_failure_keeps_its_status(self):
        for name, script in self.steps():
            for second, status in ((PASS, 0), (run_of(ran=[SLOW], failed=[SLOW]), 1)):
                with self.subTest(name, status=status):
                    if os.path.exists(os.path.join(self.tmp, "calls.jsonl")):
                        os.remove(os.path.join(self.tmp, "calls.jsonl"))
                    self.plan(FIRST, second)
                    r = self.execute(["bash", "-e", "-c", script])
                    self.assertEqual(r.returncode, status, r.stdout + r.stderr)
                    first, again = self.calls()
                    self.assertEqual(self.filters(again), [SLOW_FILTER])
                    self.assertIn("--skip-build", again)
                    self.assertEqual("--skip" in first, "--skip" in again)


if __name__ == "__main__":
    unittest.main()
