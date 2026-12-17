"""The workflows download nothing from github.com and call no `gh` command: CI runs on this forge alone."""

import os
import re
import unittest

ROOT = os.path.join(os.path.dirname(__file__), "..", "..")
WORKFLOWS = os.path.join(ROOT, ".github", "workflows")
GH_COMMAND = re.compile(r"(^|[\s;&|(`$])gh\s")


def workflow_lines():
    for name in sorted(os.listdir(WORKFLOWS)):
        if not name.endswith((".yml", ".yaml")):
            continue
        with open(os.path.join(WORKFLOWS, name), encoding="utf-8") as f:
            for number, line in enumerate(f, 1):
                if line.lstrip().startswith("#"):
                    continue
                yield name, number, line.rstrip("\n")


class WorkflowSources(unittest.TestCase):
    def test_there_are_workflows(self):
        self.assertTrue(any(True for _ in workflow_lines()))

    def test_no_github_com_url(self):
        hits = [f"{n}:{i}: {l.strip()}" for n, i, l in workflow_lines() if "github.com" in l.lower()]
        self.assertEqual(hits, [], "a workflow reaches github.com")

    def test_no_gh_command(self):
        hits = [f"{n}:{i}: {l.strip()}" for n, i, l in workflow_lines() if GH_COMMAND.search(l)]
        self.assertEqual(hits, [], "a workflow calls the gh command")

    def test_no_dependabot_config(self):
        self.assertFalse(os.path.exists(os.path.join(ROOT, ".github", "dependabot.yml")))
        self.assertFalse(os.path.exists(os.path.join(ROOT, ".github", "dependabot.yaml")))


if __name__ == "__main__":
    unittest.main()
