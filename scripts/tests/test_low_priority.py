"""scripts/low_priority.sh: local runs at background priority, CI runs as they are."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / "low_priority.sh"


class LowPriorityTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory(prefix="low-priority-")
        self.addCleanup(directory.cleanup)
        self.bin = Path(directory.name)
        self.environment = {name: value for name, value in os.environ.items()
                            if name not in ("CI", "GITHUB_ACTIONS", "MC1_LOCAL_PRIORITY")}
        # Only the fakes: the real nice is hidden (it is in /bin on a usr-merged Linux host).
        self.environment["PATH"] = str(self.bin)

    def fake(self, name):
        path = self.bin / name
        path.write_text('#!/bin/sh\necho "' + name + ' $*"\n')
        path.chmod(0o755)

    def run_script(self, *arguments, **environment):
        return subprocess.run(["/bin/sh", str(SCRIPT), *arguments], capture_output=True, text=True,
                              env=dict(self.environment, **environment), timeout=10)

    def test_a_local_run_is_niced(self):
        self.fake("nice")
        self.fake("taskpolicy")
        r = self.run_script("/bin/echo", "ran")
        self.assertEqual(r.returncode, 0, r.stderr)
        # Not background QoS: that throttles disk too and slowed local runs past their limits.
        self.assertEqual(r.stdout, "nice -n 19 /bin/echo ran\n")

    def test_without_nice_the_command_runs_as_is(self):
        r = self.run_script("/bin/echo", "ran")
        self.assertEqual(r.stdout, "ran\n")

    def test_ci_runs_the_command_as_is(self):
        self.fake("nice")
        for variable in ("CI", "GITHUB_ACTIONS"):
            r = self.run_script("/bin/echo", "ran", **{variable: "true"})
            self.assertEqual(r.stdout, "ran\n", variable)

    def test_normal_priority_can_be_asked_for(self):
        self.fake("nice")
        r = self.run_script("/bin/echo", "ran", MC1_LOCAL_PRIORITY="normal")
        self.assertEqual(r.stdout, "ran\n")

    def test_the_command_status_is_kept(self):
        r = self.run_script("/bin/sh", "-c", "exit 7")
        self.assertEqual(r.returncode, 7)

    def test_no_command_is_a_usage_error(self):
        r = self.run_script()
        self.assertEqual(r.returncode, 64)
        self.assertIn("usage", r.stderr)


if __name__ == "__main__":
    unittest.main()
