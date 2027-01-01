"""ci/changed-files.sh: the per-job replacement for workflow `paths` / `paths-ignore` filters."""

import os
import subprocess
import tempfile
import unittest

SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "ci", "changed-files.sh")
IGNORE = ["^docs/", r"\.md$"]
READER = ["^MECONReaderAPI/", "^MECONReaderClient/", r"^\.github/workflows/ci\.yml$", "^ci/backend-journey/"]


class Repo:
    """A throwaway repository with a base commit and a second commit touching `files`."""

    def __init__(self, files):
        self.files = files

    def __enter__(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.path = self._tmp.name
        self.git("init", "-q", "-b", "main")
        self.write("README.txt")
        self.commit("base")
        self.base = self.git("rev-parse", "HEAD")
        for f in self.files:
            self.write(f)
        self.commit("change")
        return self

    def __exit__(self, *exc):
        self._tmp.cleanup()

    def git(self, *a):
        return subprocess.run(["git", "-C", self.path, *a], check=True, capture_output=True, text=True).stdout.strip()

    def write(self, name):
        full = os.path.join(self.path, name)
        os.makedirs(os.path.dirname(full), exist_ok=True)
        with open(full, "a", encoding="utf-8") as f:
            f.write("x\n")
        self.git("add", name)

    def commit(self, msg):
        self.git("-c", "user.name=t", "-c", "user.email=t@example.test", "commit", "-q", "-m", msg)

    def changed(self, mode, patterns, base=None):
        out = os.path.join(self.path, ".out")
        if os.path.exists(out):
            os.remove(out)
        env = {**os.environ, "BASE_SHA": self.base if base is None else base, "GITHUB_OUTPUT": out}
        p = subprocess.run(["bash", SCRIPT, mode, *patterns], cwd=self.path, env=env, capture_output=True, text=True)
        assert p.returncode == 0, p.stderr
        with open(out, encoding="utf-8") as f:
            return f.read().strip()


class ChangedFiles(unittest.TestCase):
    def test_ignore_mode_skips_docs_and_markdown_only_changes(self):
        for files in (["docs/a.png"], ["README.md"], ["docs/x/y.txt", "notes.md"], ["sub/dir/Deep.md"]):
            with Repo(files) as r:
                self.assertEqual(r.changed("ignore", IGNORE), "changed=false", files)

    def test_ignore_mode_runs_when_any_file_is_not_ignored(self):
        for files in (["MC1/App.swift"], ["docs/a.md", "MC1/App.swift"], ["mdfile"], ["docs.txt"]):
            with Repo(files) as r:
                self.assertEqual(r.changed("ignore", IGNORE), "changed=true", files)

    def test_only_mode_runs_for_a_matching_file(self):
        for files in (["MECONReaderAPI/Sources/A.swift"], ["MECONReaderClient/Package.swift"], [".github/workflows/ci.yml"], ["ci/backend-journey/run.sh"],
                      ["README.md", "MECONReaderAPI/README.md"]):
            with Repo(files) as r:
                self.assertEqual(r.changed("only", READER), "changed=true", files)

    def test_only_mode_skips_when_nothing_matches(self):
        for files in (["MC1/App.swift"], ["MECONReaderAPIx/a"], [".github/workflows/other.yml"], ["ci/other.sh"]):
            with Repo(files) as r:
                self.assertEqual(r.changed("only", READER), "changed=false", files)

    def test_a_move_counts_its_source_path_too(self):
        # Rename detection would list only the destination, so a source file moved into
        # docs/ (or out of a package) would skip the jobs that build it.
        for source, ignore_result, only_result in (("MC1/A.swift", "changed=true", "changed=false"),
                                                   ("MECONReaderAPI/A.swift", "changed=true", "changed=true")):
            with Repo([source]) as r:
                r.base = r.git("rev-parse", "HEAD")
                os.makedirs(os.path.join(r.path, "docs"), exist_ok=True)
                r.git("mv", source, "docs/A.swift")
                r.commit("move")
                self.assertEqual(r.changed("ignore", IGNORE), ignore_result, source)
                self.assertEqual(r.changed("only", READER), only_result, source)

    def test_non_ascii_names_match_their_patterns(self):
        # Quoted, octal-escaped names would start with a quote and miss `^MECONReaderAPI/`.
        with Repo(["MECONReaderAPI/Sources/\u00e9t\u00e9.swift"]) as r:
            self.assertEqual(r.changed("only", READER), "changed=true")
        with Repo(["docs/\u00e9t\u00e9.md"]) as r:
            self.assertEqual(r.changed("ignore", IGNORE), "changed=false")

    def test_in_doubt_runs(self):
        with Repo(["docs/a.md"]) as r:
            self.assertEqual(r.changed("ignore", IGNORE, base=""), "changed=true")
            self.assertEqual(r.changed("ignore", IGNORE, base="0" * 40), "changed=true")
            self.assertEqual(r.changed("ignore", IGNORE, base="f" * 40), "changed=true")

    def test_ci_filters_only_pull_requests(self):
        # On a push to main every job must run: a docs-only commit on top of a red commit
        # would otherwise skip everything and turn main's gate green.
        workflow = os.path.join(os.path.dirname(SCRIPT), "..", ".github", "workflows", "ci.yml")
        with open(workflow, encoding="utf-8") as f:
            lines = [line.strip() for line in f if line.strip().startswith("BASE_SHA:")]
        expected = "BASE_SHA: ${{ github.event_name == 'pull_request' && github.event.pull_request.base.sha || '' }}"
        self.assertGreater(len(lines), 0)
        self.assertEqual(set(lines), {expected})

    def test_bad_usage_exits_2(self):
        p = subprocess.run(["bash", SCRIPT, "sometimes", "x"], capture_output=True, text=True)
        self.assertEqual(p.returncode, 2)


if __name__ == "__main__":
    unittest.main()
