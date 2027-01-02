"""ci/test-summary.sh, the SPM test steps of ci.yml and the UI test steps: a failed run ends with its failures and keeps its status."""

import os
import re
import subprocess
import tempfile
import textwrap
import unittest

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
SCRIPT = os.path.join(ROOT, "ci", "test-summary.sh")

ISSUE = '✘ Test "drops a frame" recorded an issue at FrameTests.swift:42:5: Expectation failed: a == b'
COMMENT = "↳ the frame was kept"
FAILED = '✘ Test "drops a frame" failed after 0.010 seconds with 1 issue.'
XCTEST = "/x/OldTests.swift:7: error: -[OldTests testOld] : XCTAssertTrue failed"
PASSES = "".join(f'✔ Test "case {n}" passed after 0.001 seconds.\n' for n in range(2500))
FAILING = f"{ISSUE}\n{COMMENT}\n{FAILED}\n{XCTEST}\n{PASSES}"


class TestSummary(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)

    def fake(self, output, status):
        """A `swift` that prints `output` and exits with `status`; `build` succeeds silently."""
        data = os.path.join(self.tmp.name, "output")
        with open(data, "w", encoding="utf-8") as f:
            f.write(output)
        path = os.path.join(self.tmp.name, "swift")
        with open(path, "w", encoding="utf-8") as f:
            f.write(f'#!/bin/sh\n[ "$1" = build ] && exit 0\ncat "{data}"\nexit {status}\n')
        os.chmod(path, 0o755)
        return path

    def run_command(self, args, **env):
        return subprocess.run(args, cwd=ROOT, env={**os.environ, **env}, capture_output=True,
                              encoding="utf-8", timeout=60)

    def assert_summary_at_end(self, out):
        tail = out.splitlines()[-200:]
        self.assertIn("===== Failed tests =====", tail)
        block = tail[tail.index("===== Failed tests ====="):]
        for line in (ISSUE, COMMENT, FAILED, XCTEST):
            self.assertIn(line, block)
        self.assertEqual(block[-1], "===== End of failed tests =====")

    def test_a_failed_run_ends_with_its_failures_and_keeps_its_status(self):
        r = self.run_command(["bash", SCRIPT, "run", self.fake(FAILING, 7), "test"])
        self.assertEqual(r.returncode, 7)
        self.assert_summary_at_end(r.stdout)

    def test_a_passing_run_prints_no_summary(self):
        r = self.run_command(["bash", SCRIPT, "run", self.fake(PASSES, 0), "test"])
        self.assertEqual(r.returncode, 0)
        self.assertEqual(r.stdout, PASSES)

    def test_a_failure_without_a_recognised_line_shows_the_end_of_the_run(self):
        r = self.run_command(["bash", SCRIPT, "run", self.fake("compiling\nboom\n", 1), "test"])
        self.assertEqual(r.returncode, 1)
        self.assertIn("No failure line recognised", r.stdout)
        self.assertIn("boom", r.stdout.split("No failure line recognised")[1])

    def test_a_crash_written_into_the_middle_of_a_line_is_shown(self):
        crash = "✔ Test \"a fraerror: Process 'x' exited with unexpected signal code 11"
        r = self.run_command(["bash", SCRIPT, "run", self.fake(f"{crash}\n{PASSES}", 1), "test"])
        self.assertEqual(r.stdout.splitlines()[-3:], ["===== Failed tests =====", crash, "===== End of failed tests ====="])

    def test_a_crash_keeps_its_reason(self):
        crash = 'Foo.swift:3: Fatal error: boom\nerror: Exited with unexpected signal code 5\n'
        r = self.run_command(["bash", SCRIPT, "run", self.fake(PASSES + crash, 1), "test"])
        self.assertEqual(r.returncode, 1)
        block = r.stdout.split("===== Failed tests =====")[1]
        self.assertIn("Foo.swift:3: Fatal error: boom", block)
        self.assertIn("error: Exited with unexpected signal code 5", block)

    def ci_steps(self):
        with open(os.path.join(ROOT, ".github", "workflows", "ci.yml"), encoding="utf-8") as f:
            text = f.read()
        for name in ("Test MeshCore", "Test MC1Services"):
            block = re.search(rf"- name: {name}\n.*?run: \|\n((?:          .*\n|\n)+)", text, re.DOTALL)
            yield name, textwrap.dedent(block.group(1))

    def run_step(self, script, output, status):
        self.fake(output, status)
        return self.run_command(["bash", "-e", "-c", script], RUNNER_TEMP=self.tmp.name,
                                MESHCORE_SCRATCH=self.tmp.name, SERVICES_SCRATCH=self.tmp.name,
                                PATH=self.tmp.name + os.pathsep + os.environ["PATH"])

    def test_the_ci_test_steps_end_with_the_failures_and_keep_the_status(self):
        for name, script in self.ci_steps():
            with self.subTest(name):
                r = self.run_step(script, FAILING, 7)
                self.assertEqual(r.returncode, 7, r.stderr)
                self.assert_summary_at_end(r.stdout)

    def test_the_ci_test_steps_show_a_passing_run_and_no_summary(self):
        for name, script in self.ci_steps():
            with self.subTest(name):
                r = self.run_step(script, PASSES, 0)
                self.assertEqual(r.returncode, 0, r.stderr)
                self.assertEqual(r.stdout, PASSES)

    # The job log keeps the last 60 lines of each xcodebuild run, and those name the failed test but not why.
    UI_STEPS = [("screenshots.yml", "Capture the screenshots", ["iphone-17e", "ipad-13"]),
                ("screenshots.yml", "Run the acceptance tests", ["AcceptanceDemoTests", "AcceptanceTests"]),
                ("review-demo.yml", "Run the review demo test (Release)", None)]

    def run_ui_step(self, workflow, name, fails_on):
        """Runs the step with a fake xcodebuild, which fails when its arguments hold `fails_on`."""
        with open(os.path.join(ROOT, ".github", "workflows", workflow), encoding="utf-8") as f:
            block = re.search(rf"- name: {re.escape(name)}\n[\s\S]*?run: \|\n((?:          .*\n|\n)+)", f.read())
        fakes = {"xcrun": "#!/bin/sh\n",
                 "xcodebuild": f'#!/bin/sh\necho "{XCTEST}"\nseq 200\ncase "$*" in *{fails_on}*) exit 65;; esac\n'}
        for command, text in fakes.items():
            path = os.path.join(self.tmp.name, command)
            with open(path, "w", encoding="utf-8") as f:
                f.write(text)
            os.chmod(path, 0o755)
        with open(os.path.join(self.tmp.name, "devices.txt"), "w", encoding="utf-8") as f:
            f.write("iphone-17e|A\nipad-13|B\n")
        with open(os.path.join(self.tmp.name, "review-demo-udid.txt"), "w", encoding="utf-8") as f:
            f.write("C\n")
        return self.run_command(["bash", "-e", "-o", "pipefail", "-c", textwrap.dedent(block.group(1))], RUNNER_TEMP=self.tmp.name,
                                MC1_SIM_SLOT_HELD="1", UDID="D", PATH=self.tmp.name + os.pathsep + os.environ["PATH"])

    def test_the_ui_test_steps_say_why_a_test_failed(self):
        for workflow, name, runs in self.UI_STEPS:
            for failing in runs or ["xcresult"]:
                with self.subTest(f"{name}: {failing}"):
                    r = self.run_ui_step(workflow, name, failing if runs is None else f"/{failing}")
                    self.assertEqual(r.returncode, 1, r.stderr)
                    self.assertEqual(r.stdout.count("===== Failed tests ====="), 1)
                    block = r.stdout.split("===== Failed tests =====")
                    self.assertIn(XCTEST, block[1].split("===== End of failed tests =====")[0])
                    if runs:
                        self.assertTrue(block[0].rstrip().endswith(f"{failing}:"))

    def test_the_ui_test_steps_print_no_summary_when_they_pass(self):
        for workflow, name, _ in self.UI_STEPS:
            with self.subTest(name):
                r = self.run_ui_step(workflow, name, "nothing-fails")
                self.assertEqual(r.returncode, 0, r.stderr)
                self.assertNotIn("Failed tests", r.stdout)


if __name__ == "__main__":
    unittest.main()
