"""Links to this project's repositories point to the forge that hosts them, not the old GitHub pages."""

import os
import re
import subprocess
import unittest

ROOT = os.path.join(os.path.dirname(__file__), "..", "..")
OLD = re.compile(r"github\.com/hoejriis/")
# Contract pins record the repository a contract was copied from, at the time it was
# pinned; they and the tests that read them keep that record as it was.
KEEP = re.compile(r"^MECONReaderAPI/(Contract/PIN[^/]*\.md|Tests/.*PinTests\.swift)$")
SUFFIXES = (".swift", ".md", ".plist", ".yml", ".yaml", ".json", ".strings", ".xcstrings")


def tracked_files():
    out = subprocess.run(["git", "ls-files"], cwd=ROOT, capture_output=True, text=True, check=True).stdout
    return [p for p in out.splitlines() if p.endswith(SUFFIXES)]


class RepoLinks(unittest.TestCase):
    def test_no_link_to_the_old_github_pages(self):
        found = []
        for path in tracked_files():
            if KEEP.match(path) or path == "scripts/tests/test_repo_links.py":
                continue
            with open(os.path.join(ROOT, path), encoding="utf-8", errors="replace") as handle:
                for number, line in enumerate(handle, 1):
                    if OLD.search(line):
                        found.append(f"{path}:{number}")
        self.assertEqual(found, [])

    def test_the_in_app_links_open_the_forge(self):
        for path, needle in (
            ("MC1/Views/Settings/FeedbackView.swift", "https://git.deimos.dk/hoejriis/mecon-app/issues"),
            (
                "MC1/Views/Settings/Sections/AboutSection.swift",
                "https://git.deimos.dk/hoejriis/mecon-app/src/branch/main/docs/PRIVACY.md",
            ),
        ):
            with self.subTest(path=path), open(os.path.join(ROOT, path), encoding="utf-8") as handle:
                self.assertIn(needle, handle.read())


if __name__ == "__main__":
    unittest.main()
