"""Documentation links to this owner's repositories use GitHub, which mirrors each forge repository.

Tracker links (Issues, new Issue, tags), the clone URL and the in-app Feedback link stay on the forge, where Issues, pull
requests, CI and release tags live. No forge ``src/branch`` documentation link may remain in tracked
text files, except in the vendored contract copies, which are never edited here,
and the in-app privacy link, which opens the forge's copy.
"""

import os
import re
import subprocess
import unittest

ROOT = os.path.join(os.path.dirname(__file__), "..", "..")
FORGE_DOC = re.compile(r"git\.deimos\.dk/[^\s)\]\"'`]*/src/branch/")
FORGE_LINK = re.compile(r"git\.deimos\.dk/hoejriis/[^\s)\]\"'`]*")
ABOUT = "MC1/Views/Settings/Sections/AboutSection.swift"
PRIVACY = "https://git.deimos.dk/hoejriis/mecon-app/src/branch/main/docs/PRIVACY.md"
SUFFIXES = (".swift", ".md", ".yml", ".yaml", ".json", ".strings", ".xcstrings")
SELF = "scripts/tests/test_repo_links.py"
DOC_FILES = (
    "README.md",
    "docs/ARCHITECTURE.md",
    "docs/ROADMAP.md",
    "docs/UPSTREAM.md",
    "CONTRIBUTING.md",
    "TRANSLATIONS.md",
)


def vendored(path):
    return path.startswith("MECONReaderAPI/Contract/") and path.count("/") >= 3


def tracked_files():
    out = subprocess.run(["git", "ls-files"], cwd=ROOT, capture_output=True, text=True, check=True).stdout
    return [p for p in out.splitlines() if p.endswith(SUFFIXES) and p != SELF and not vendored(p)]


def lines(path):
    with open(os.path.join(ROOT, path), encoding="utf-8", errors="replace") as handle:
        yield from enumerate(handle, 1)


class RepoLinks(unittest.TestCase):
    def test_no_forge_source_link_is_left(self):
        found = [
            f"{p}:{n}"
            for p in tracked_files()
            for n, line in lines(p)
            if FORGE_DOC.search(line.replace(f'"{PRIVACY}"', "") if p == ABOUT else line)
        ]
        self.assertEqual(found, [])

    def test_documentation_links_use_github(self):
        count = 0
        for path in DOC_FILES:
            for number, line in lines(path):
                for link in FORGE_LINK.findall(line):
                    self.assertTrue(
                        link.endswith(("/issues", "/tags", "/mecon-app.git")) or link.rstrip("/.") == "git.deimos.dk/hoejriis/mecon-app",
                        f"{path}:{number}: {link}",
                    )
                count += line.count("github.com/hoejriis/")
        self.assertGreater(count, 0)

    def test_tracker_links_use_the_forge(self):
        for path in tracked_files():
            if path == "CONTRIBUTING.md":  # names the mirror's Issues for people without a forge account
                continue
            for number, line in lines(path):
                self.assertNotRegex(line, r"github\.com/hoejriis/[^\s)\]\"'`]*/issues", f"{path}:{number}")

    def test_the_in_app_links(self):
        for path, needle in (
            ("MC1/Views/Settings/FeedbackView.swift", "https://git.deimos.dk/hoejriis/mecon-app/issues"),
            (ABOUT, f'"{PRIVACY}"'),
            ("MC1/Views/Settings/MeconAboutRows.swift", '"https://git.deimos.dk/hoejriis/mecon-app"'),
        ):
            with self.subTest(path=path), open(os.path.join(ROOT, path), encoding="utf-8") as handle:
                self.assertIn(needle, handle.read())

    def test_security_and_contributing_name_the_github_channels(self):
        for path, needle in (
            ("SECURITY.md", "https://github.com/hoejriis/mecon-app/security/advisories/new"),
            ("CONTRIBUTING.md", "https://github.com/hoejriis/mecon-app/issues"),
        ):
            with self.subTest(path=path), open(os.path.join(ROOT, path), encoding="utf-8") as handle:
                self.assertIn(needle, handle.read())


if __name__ == "__main__":
    unittest.main()
