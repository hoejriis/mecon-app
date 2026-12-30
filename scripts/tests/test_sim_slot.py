import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import tempfile
import time
import unittest


SCRIPTS = Path(__file__).resolve().parents[1]
SLOT = SCRIPTS / "sim_slot.py"


class SimSlotTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory(prefix="sim-slot-")
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.slot = self.root / "slot"
        self.environment = {name: value for name, value in os.environ.items()
                            if not name.startswith("MC1_SIM_SLOT")}
        self.environment["MC1_SIM_SLOT_DIR"] = str(self.slot)
        self.started = []

    def tearDown(self):
        # Each call has its own process group, so this also ends a command its wrapper left behind.
        for process in self.started:
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except (ProcessLookupError, PermissionError):  # macOS: only the unreaped leader is left
                pass
            process.communicate(timeout=10)

    def start(self, *arguments, env=None, command=None):
        process = subprocess.Popen(command or [sys.executable, str(SLOT), *arguments],
                                   env=dict(self.environment, **(env or {})), text=True,
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                   start_new_session=True)
        self.started.append(process)
        return process

    def call(self, *arguments, env=None, command=None):
        process = self.start(*arguments, env=env, command=command)
        output, errors = process.communicate(timeout=20)
        return process.returncode, output, errors

    def wait_for(self, path):
        deadline = time.monotonic() + 10
        while not path.exists():
            self.assertLess(time.monotonic(), deadline, f"{path.name} never appeared")
            time.sleep(0.02)

    def hold(self, label="holder", seconds=30):
        ready = self.root / f"ready-{len(self.started)}"
        process = self.start("--label", label, "--", "sh", "-c", f"touch '{ready}'; exec sleep {seconds}")
        self.wait_for(ready)
        return process

    def log(self):
        return (self.slot / "slot.log").read_text().splitlines()

    def test_concurrent_calls_run_one_after_the_other(self):
        script = ("import sys, time; a = time.time(); time.sleep(0.8); "
                  "open(sys.argv[1], 'w').write(f'{a} {time.time()}')")
        marks = [self.root / "one", self.root / "two"]
        processes = [self.start("--", sys.executable, "-c", script, str(mark)) for mark in marks]
        for process in processes:
            _, errors = process.communicate(timeout=20)
            self.assertEqual(process.returncode, 0, errors)
        first, second = sorted([float(value) for value in mark.read_text().split()] for mark in marks)
        self.assertGreaterEqual(second[0], first[1])

    def test_try_exits_75_while_held_and_names_the_holder(self):
        self.hold("the holder")
        marker = self.root / "ran"
        status, _, errors = self.call("--try", "--", "touch", str(marker))
        self.assertEqual(status, 75, errors)
        self.assertIn("'the holder'", errors)
        self.assertRegex(errors, r"since \d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ")
        self.assertFalse(marker.exists())

    def test_wait_times_out_with_75(self):
        self.hold()
        for arguments, env in ((["--wait", "1"], None), ([], {"MC1_SIM_SLOT_WAIT": "1"})):
            started = time.monotonic()
            status, _, errors = self.call(*arguments, "--", "true", env=env)
            self.assertEqual(status, 75, errors)
            self.assertGreaterEqual(time.monotonic() - started, 1)
            self.assertIn("waiting for the simulator slot", errors)
            self.assertIn("gave up", errors)

    def test_exit_status_passes_through(self):
        status, _, errors = self.call("--", "sh", "-c", "exit 3")
        self.assertEqual(status, 3, errors)
        self.assertRegex(self.log()[-1], r" release .* status=3 ")

    def test_signals_reach_the_command_and_end_the_wrapper_the_same_way(self):
        for signum in (signal.SIGINT, signal.SIGTERM):
            process = self.hold()
            process.send_signal(signum)
            process.communicate(timeout=10)
            self.assertEqual(process.returncode, -signum)
            self.assertIn(f" release pid={process.pid} ", self.log()[-1])
            self.assertIn(f" status={128 + signum} ", self.log()[-1])
            self.assertEqual(self.call("--try", "--", "true")[0], 0)

    def test_lock_is_released_when_the_holder_is_killed(self):
        process = self.hold()
        os.kill(process.pid, signal.SIGKILL)
        process.wait(timeout=10)
        # The command outlives its killed wrapper: it must not have the lock.
        os.killpg(process.pid, 0)
        status, _, errors = self.call("--try", "--", "true")
        self.assertEqual(status, 0, errors)

    def test_off_bypasses_the_lock(self):
        self.hold()
        status, output, errors = self.call("--try", "--", "echo", "ran", env={"MC1_SIM_SLOT": "off"})
        self.assertEqual((status, output), (0, "ran\n"), errors)

    def test_log_has_acquire_and_release_lines(self):
        self.call("--label", "logged run", "--", "true")
        acquire, release = self.log()
        time_and_pid = r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ %s pid=\d+ waited=\d+\.\d "
        self.assertRegex(acquire, time_and_pid % "acquire" + 'status=- label="logged run"$')
        self.assertRegex(release, time_and_pid % "release" + 'status=0 label="logged run"$')

    def test_the_log_counts_the_seconds_waited(self):
        self.hold(seconds=1)
        self.assertEqual(self.call("--label", "second", "--", "true")[0], 0)
        line = next(line for line in self.log() if " acquire " in line and '"second"' in line)
        self.assertGreater(float(re.search(r"waited=([\d.]+)", line).group(1)), 0.3)

    def test_a_call_inside_the_slot_does_not_wait_for_itself(self):
        status, output, errors = self.call(
            "--", sys.executable, str(SLOT), "--try", "--", "echo", "inner")
        self.assertEqual((status, output), (0, "inner\n"), errors)

    def test_a_leftover_marker_does_not_bypass_the_lock(self):
        self.hold()
        status, _, errors = self.call("--try", "--", "true", env={"MC1_SIM_SLOT_HELD": "1"})
        self.assertEqual(status, 75, errors)

    def fake_tools(self):
        """Simulator tools that only record a call, so a script that skips the slot harms nothing."""
        tools = self.root / "bin"
        tools.mkdir()
        called = self.root / "called"
        for name in ("make", "xcodebuild", "xcodegen", "swiftgen", "xcsift", "xcrun", "sample"):
            (tools / name).write_text(f"#!/bin/sh\necho {name} >>'{called}'\nexit 1\n")
            (tools / name).chmod(0o755)
        return {"PATH": f"{tools}:{os.environ['PATH']}", "MC1_SIM_SLOT_WAIT": "0"}, called

    def test_the_app_suite_runner_takes_the_slot(self):
        self.hold()
        env, called = self.fake_tools()
        artifacts = self.root / "artifacts"
        status, _, errors = self.call(env=env, command=[
            sys.executable, str(SCRIPTS / "test-app-ci.py"), "--artifacts", str(artifacts),
            "--", "-only-testing:MC1Tests/Example"])
        self.assertEqual(status, 75, errors)
        self.assertFalse(artifacts.exists())
        self.assertFalse(called.exists())
        self.assertIn('label="test-app-ci MC1Tests/Example"', self.log()[-1])

    def test_the_push_flow_takes_the_slot(self):
        self.hold()
        env, called = self.fake_tools()
        out = self.root / "out"
        status, _, errors = self.call(env=dict(env, PUSH_FLOW_OUT=str(out)),
                                      command=["sh", str(SCRIPTS / "push_flow.sh")])
        self.assertEqual(status, 75, errors)
        self.assertFalse(out.exists())
        self.assertFalse(called.exists())
        self.assertIn('label="push_flow"', self.log()[-1])


if __name__ == "__main__":
    unittest.main()
