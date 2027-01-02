"""`make check` and the gating jobs of ci.yml must name the same jobs, in the same order."""

import os
import re
import unittest

AFTER_GATE = ("release-candidate",)
ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..")


def read(*parts):
    with open(os.path.join(ROOT, *parts), encoding="utf-8") as f:
        return f.read()


def ci_jobs(text):
    """Job ids of ci.yml in file order, and the ids the gate job needs."""
    body = text.split("\njobs:\n", 1)[1]
    ids = re.findall(r"^  ([a-z0-9][a-z0-9-]*):\s*$", body, re.MULTILINE)
    gate = body.split("\n  gate:\n", 1)[1]
    needs = re.search(r"^    needs:\n((?:      - .+\n)+)", gate, re.MULTILINE).group(1)
    return ids, re.findall(r"^      - (\S+)", needs, re.MULTILINE)


def make_var(text, name):
    m = re.search(rf"^{name} :=(.*)$", text, re.MULTILINE)
    return m.group(1).split() if m else []


def make_recipe(text, target):
    """Command lines of a target's recipe (tab-indented lines after `target:`)."""
    m = re.search(rf"^{re.escape(target)}:.*\n((?:\t.*\n)+)", text, re.MULTILINE)
    return [line.strip() for line in m.group(1).splitlines()] if m else []


class Parity(unittest.TestCase):
    def setUp(self):
        self.ids, self.needs = ci_jobs(read(".github", "workflows", "ci.yml"))
        self.make = read("Makefile")
        pairs = [j.split(":") for j in make_var(self.make, "CHECK_JOBS")]
        self.check_jobs = [a for a, _ in pairs]
        self.check_targets = [b for _, b in pairs]
        self.ci_only = make_var(self.make, "CI_ONLY_JOBS")

    def test_the_gate_needs_every_other_job(self):
        # Jobs after the gate (release-candidate) only run once it succeeded; they gate nothing.
        before = self.ids[:self.ids.index("gate")]
        after = self.ids[self.ids.index("gate") + 1:]
        self.assertEqual(after, list(AFTER_GATE))
        self.assertEqual(sorted(self.needs), sorted(before))

    def test_make_check_covers_every_gating_job_exactly_once(self):
        self.assertTrue(self.check_jobs)
        self.assertEqual(sorted(self.check_jobs + self.ci_only), sorted(self.needs))
        self.assertEqual(len(set(self.check_jobs + self.ci_only)), len(self.check_jobs + self.ci_only))

    def test_make_check_runs_the_jobs_in_ci_order(self):
        in_ci_order = [j for j in self.ids if j in self.check_jobs]
        self.assertEqual(self.check_jobs, in_ci_order)

    def test_every_target_exists_and_the_check_target_runs_them(self):
        self.assertRegex(self.make, re.compile(r"^check: \$\(foreach j,\$\(CHECK_JOBS\),\$\(word 2,\$\(subst :, ,\$j\)\)\)", re.M))
        for target in self.check_targets:
            self.assertRegex(self.make, re.compile(rf"^{re.escape(target)}:", re.M), target)

    def test_script_tests_run_in_ci_are_the_ones_make_runs(self):
        ci = read(".github", "workflows", "ci.yml")
        scripts = ci.split("\n  scripts:\n", 1)[1].split("\n  spm-tests:\n", 1)[0]
        in_ci = re.findall(r"run: (python3 scripts/tests/\S+ -v)", scripts)
        self.assertTrue(in_ci)
        self.assertEqual(in_ci, make_recipe(self.make, "test-scripts"))

    def test_lint_target_runs_the_lint_jobs_commands(self):
        ci = read(".github", "workflows", "ci.yml")
        lint_linux = ci.split("\n  lint-linux:\n", 1)[1].split("\n  linting:\n", 1)[0]
        linting = ci.split("\n  linting:\n", 1)[1].split("\n  scripts:\n", 1)[0]
        for job, command in ((lint_linux, "swiftlint lint --strict"), (lint_linux, "swiftformat --lint --strict ."),
                             (linting, "swiftgen config run --config swiftgen.yml")):
            self.assertIn(command, job)
            self.assertIn(command, make_recipe(self.make, "lint"))

    def test_the_mac_test_jobs_wait_for_the_linux_lint(self):
        ci = read(".github", "workflows", "ci.yml")
        for name in ("spm-tests", "app-tests"):
            job = re.split(r"\n  (?=[a-z0-9-]+:\n)", ci.split(f"\n  {name}:\n", 1)[1])[0]
            self.assertIn("\n    needs: [changes, lint-linux]\n", "\n" + job)
            # Read the whole `${{ }}` expression: a folded `if: >-` block would hide what follows.
            condition = re.search(r"^    if: (\$\{\{ .* \}\})$", job, re.MULTILINE).group(1)
            # A status function would let the job run after a failed lint.
            self.assertNotRegex(condition, r"(always|cancelled|failure)\(")

    def test_the_linux_lint_is_skipped_only_when_the_mac_test_jobs_are(self):
        # A skipped lint-linux skips the Mac test jobs, and the gate counts skipped as passed, so
        # lint-linux may run on no narrower condition than theirs: each of theirs must require
        # lint-linux's whole condition, joined by `&&` only.
        ci = read(".github", "workflows", "ci.yml")

        def condition(name):
            job = re.split(r"\n  (?=[a-z0-9-]+:\n)", ci.split(f"\n  {name}:\n", 1)[1])[0]
            return re.search(r"^    if: \$\{\{ (.*) \}\}$", job, re.MULTILINE).group(1)

        lint = condition("lint-linux")
        self.assertEqual(lint, "needs.changes.outputs.code != 'false'")
        lint_job = ci.split("\n  lint-linux:\n", 1)[1].split("\n  linting:\n", 1)[0]
        self.assertIn("\n    needs: changes\n", lint_job)
        # Its steps skip on the same filter as the macOS lint job's, so a code change always lints.
        linting = ci.split("\n  linting:\n", 1)[1].split("\n  scripts:\n", 1)[0]
        step_filter = "run: ci/changed-files.sh ignore '^docs/' '\\.md$'"
        self.assertIn(step_filter, lint_job)
        self.assertIn(step_filter, linting)
        for name in ("spm-tests", "app-tests"):
            terms = [t.strip() for t in condition(name).split("&&")]
            self.assertNotIn("||", condition(name), name)
            self.assertIn(lint, terms, name)

    def test_package_and_app_targets_exist_in_the_makefile_for_the_ci_jobs(self):
        ci = read(".github", "workflows", "ci.yml")
        self.assertIn("swift test --package-path MeshCore", ci)
        self.assertIn("swift test --package-path MC1Services", ci)
        self.assertRegex(self.make, re.compile(r"^test-packages: test-meshcore test-services", re.M))


if __name__ == "__main__":
    unittest.main()
