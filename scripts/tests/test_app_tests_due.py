"""ci/app_tests_due.py: a pull request runs the app suite only on an approved head or with `full-ci`."""

import io
import json
import os
import re
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from unittest import mock

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..")
sys.path.insert(0, os.path.join(ROOT, "ci"))
import app_tests_due as due  # noqa: E402

HEAD = "a" * 40
OLDER = "b" * 40


def payload(labels=()):
    return {"pull_request": {"number": 7, "head": {"sha": HEAD}, "user": {"login": "author"},
                             "labels": [{"name": name} for name in labels]}}


def review(**override):
    data = {"state": "APPROVED", "commit_id": HEAD, "official": True, "stale": False, "dismissed": False, "user": {"login": "reviewer"}}
    data.update(override)
    return data


def decide(reviews=(), labels=(), event="pull_request"):
    with redirect_stdout(io.StringIO()):
        return due.decide(event, payload(labels), lambda number: list(reviews))[0]


def unreachable(number):
    raise OSError("unreachable")


class Decide(unittest.TestCase):
    def test_push_runs(self):
        self.assertTrue(decide(event="push"))

    def test_no_reviews_skips(self):
        self.assertFalse(decide())

    def test_approval_of_the_head_runs(self):
        self.assertTrue(decide([review()]))
        self.assertTrue(decide([review(state="COMMENT"), review()]))

    def test_approval_of_an_older_head_skips(self):
        self.assertFalse(decide([review(commit_id=OLDER)]))

    def test_stale_or_dismissed_approval_skips(self):
        self.assertFalse(decide([review(stale=True)]))
        self.assertFalse(decide([review(dismissed=True)]))

    def test_unofficial_approval_skips(self):
        # An approval by an account without approval rights does not count towards the merge rule, nor here.
        self.assertFalse(decide([review(official=False)]))

    def test_authors_own_approval_skips(self):
        self.assertFalse(decide([review(user={"login": "author"})]))
        self.assertFalse(decide([review(user={"login": "Author"})]))

    def test_incomplete_review_skips(self):
        for missing in ("state", "commit_id", "official", "stale", "dismissed", "user"):
            row = review()
            del row[missing]
            self.assertFalse(decide([row]), missing)

    def test_other_states_skip(self):
        for state in ("COMMENT", "REQUEST_CHANGES", "PENDING", "REQUEST_REVIEW"):
            self.assertFalse(decide([review(state=state)]), state)

    def test_full_ci_label_runs_without_asking_the_api(self):
        self.assertTrue(due.decide("pull_request", payload(["full-ci"]), unreachable)[0])

    def test_other_labels_skip(self):
        self.assertFalse(decide(labels=["app-tests"]))

    def test_api_error_skips_with_a_warning(self):
        out = io.StringIO()
        with redirect_stdout(out):
            self.assertFalse(due.decide("pull_request", payload(), unreachable)[0])
        self.assertIn("::warning", out.getvalue())

    def test_unreadable_answers_skip(self):
        with redirect_stdout(io.StringIO()):
            self.assertFalse(due.decide("pull_request", payload(), lambda n: ["not a review"])[0])
            self.assertFalse(due.decide("pull_request", {}, lambda n: [review()])[0])


class Fetch(unittest.TestCase):
    def test_reads_every_page(self):
        pages = [[review(state="COMMENT")], [review()], []]
        answers = [io.BytesIO(json.dumps(page).encode()) for page in pages]
        with mock.patch("urllib.request.urlopen", side_effect=answers) as urlopen:
            rows = due.fetch_all_reviews("https://forge.invalid", "o/r", 7)
        self.assertEqual(rows, pages[0] + pages[1])
        self.assertIn("/api/v1/repos/o/r/pulls/7/reviews?page=3", urlopen.call_args.args[0].full_url)

    def test_an_error_object_is_not_a_review_list(self):
        with mock.patch("urllib.request.urlopen", return_value=io.BytesIO(b'{"message": "not found"}')):
            with self.assertRaises(ValueError):
                due.fetch_all_reviews("https://forge.invalid", "o/r", 7)


class Main(unittest.TestCase):
    def run_main(self, event, event_payload):
        with tempfile.TemporaryDirectory() as tmp:
            event_path, output = os.path.join(tmp, "event.json"), os.path.join(tmp, "output")
            with open(event_path, "w", encoding="utf-8") as f:
                f.write(event_payload)
            env = {"GITHUB_EVENT_NAME": event, "GITHUB_EVENT_PATH": event_path, "GITHUB_OUTPUT": output}
            with mock.patch.dict(os.environ, env), redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
                self.assertEqual(due.main(), 0)
            with open(output, encoding="utf-8") as f:
                return f.read()

    def test_writes_the_output(self):
        self.assertEqual(self.run_main("pull_request", json.dumps(payload(["full-ci"]))), "due=true\n")
        self.assertEqual(self.run_main("pull_request", "not json"), "due=false\n")
        self.assertEqual(self.run_main("push", "{}"), "due=true\n")


class Workflow(unittest.TestCase):
    def setUp(self):
        with open(os.path.join(ROOT, ".github", "workflows", "ci.yml"), encoding="utf-8") as f:
            self.ci = f.read()

    def gate(self, event, code, app_tests):
        """Run the gate job's script with every needed job succeeded or skipped; return its exit code."""
        script = self.ci.split("python3 - <<'PY'\n", 1)[1].split("\n          PY\n", 1)[0]
        script = "\n".join(line[10:] for line in script.splitlines())
        needs = {"changes": {"result": "success", "outputs": {"code": code, "app_tests": app_tests}},
                 "app-tests": {"result": "skipped"}}
        env = {"NEEDS": json.dumps(needs), "EVENT": event}
        with mock.patch.dict(os.environ, env), redirect_stdout(io.StringIO()):
            try:
                exec(compile(script, "gate", "exec"), {})
            except SystemExit as stop:
                return stop.code
        return 0

    def test_gate_is_red_while_the_app_suite_waits_for_an_approval(self):
        self.assertEqual(self.gate("pull_request", "true", "false"), 1)
        self.assertEqual(self.gate("pull_request", "true", "true"), 0)
        self.assertEqual(self.gate("pull_request", "false", "false"), 0)
        self.assertEqual(self.gate("push", "false", "false"), 0)

    def test_the_app_suite_follows_the_decision(self):
        job = self.ci.split("\n  app-tests:\n", 1)[1].split("\n    steps:\n", 1)[0]
        self.assertIn("needs.changes.outputs.app_tests != 'false'", job)
        self.assertRegex(self.ci, re.compile(r"^    types: \[opened, synchronize, reopened, labeled\]$", re.M))

    def job(self, name):
        return re.split(r"\n  [\w-]+:\n", self.ci.split(f"\n  {name}:\n", 1)[1], maxsplit=1)[0]

    def test_the_gate_and_the_changes_job_are_wired_as_the_tests_above_assume(self):
        self.assertIn("\n          EVENT: ${{ github.event_name }}\n", self.job("gate"))
        changes = self.job("changes")
        self.assertIn("\n      app_tests: ${{ steps.tested.outputs.tested == 'true' && 'false' || steps.app_tests.outputs.due"
                      " || 'true' }}\n", changes)
        step = next(s for s in changes.split("\n      - ") if "\n        run: python3 ci/app_tests_due.py\n" in s + "\n")
        self.assertIn("\n        id: app_tests\n", step)
        self.assertIn("\n        if: ${{ github.event_name == 'pull_request' }}\n", step)

    def cancels(self, action, label="", event="pull_request"):
        """Evaluate the workflow's cancel-in-progress expression for one event."""
        expression = re.search(r"^  cancel-in-progress: \$\{\{ (.+) \}\}$", self.ci, re.M).group(1)
        for name, value in (("github.event.label.name", label), ("github.event.action", action), ("github.event_name", event)):
            expression = expression.replace(name, repr(value))
        expression = expression.replace("&&", " and ").replace("||", " or ").replace("!contains", "not contains")
        return eval(expression, {"contains": lambda text, part: part in text})

    def test_only_a_push_or_a_label_that_starts_the_suite_cancels_the_run_in_progress(self):
        self.assertTrue(self.cancels("synchronize"))
        for action in ("labeled", "label_updated"):  # GitHub's name for the action, and this forge's
            self.assertTrue(self.cancels(action, "app-tests"))
            self.assertTrue(self.cancels(action, "full-ci"))
            self.assertFalse(self.cancels(action, "bug"))
            self.assertFalse(self.cancels(action))
        self.assertFalse(self.cancels("label_cleared", "app-tests"))
        self.assertFalse(self.cancels("", event="push"))


if __name__ == "__main__":
    unittest.main()
