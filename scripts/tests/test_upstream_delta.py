"""ci/upstream_delta.py: the register of upstream files this repository changes."""

import contextlib
import io
import os
import sys
import tempfile
import unittest
from unittest import mock

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..")
sys.path.insert(0, os.path.join(ROOT, "ci"))
import upstream_delta as delta  # noqa: E402

PIN = "0123456789abcdef0123456789abcdef01234567"
DOC = f"""# Upstream baseline

## Pinned revision

| | |
|---|---|
| Commit | `{PIN}` |

## Local changes to upstream files

| Key | Change | Reason |
|---|---|---|
| `readme` | Own README. | Ours. |
| `theme-removal` | One theme. | Ours. |

## License inventory

| `not-a-key` | x | x |
"""
NAME_STATUS = "M\tREADME.md\nD\tTheme/Old.swift\nR087\tTheme/A.json\tTheme/B.json\nA\tnew.swift\n"
REGISTER = (
    "path\tstatus\tchange\n"
    "README.md\tM\treadme\n"
    "Theme/A.json\tR\ttheme-removal,readme\n"
    "Theme/Old.swift\tD\ttheme-removal\n"
)


class Parsers(unittest.TestCase):
    def test_pin_is_read_from_the_doc_table(self):
        self.assertEqual(delta.read_pin(DOC), PIN)

    def test_missing_pin_is_an_error(self):
        with self.assertRaises(delta.Problem):
            delta.read_pin(DOC.replace(PIN, "v1.9.0"))

    def test_keys_come_from_the_local_changes_table_only(self):
        self.assertEqual(delta.read_keys(DOC), {"readme", "theme-removal"})

    def test_name_status_uses_the_upstream_path_of_a_rename(self):
        changed, added = delta.parse_name_status(NAME_STATUS)
        self.assertEqual(changed, {"README.md": "M", "Theme/Old.swift": "D", "Theme/A.json": "R"})
        self.assertEqual(added, 1)

    def test_type_change_counts_as_modified(self):
        self.assertEqual(delta.parse_name_status("T\tlink\n"), ({"link": "M"}, 0))

    def test_unexpected_git_line_is_an_error(self):
        with self.assertRaises(delta.Problem):
            delta.parse_name_status("U\tfile\n")

    def test_register_needs_its_header(self):
        with self.assertRaises(delta.Problem):
            delta.parse_register("README.md\tM\treadme\n")


class Check(unittest.TestCase):
    def problems(self, name_status=NAME_STATUS, register=REGISTER):
        return delta.check(name_status, register, DOC)[1]

    def test_clean_case(self):
        counts, problems = delta.check(NAME_STATUS, REGISTER, DOC)
        self.assertEqual(problems, [])
        self.assertEqual(counts, {"modified": 1, "deleted": 1, "renamed": 1, "added": 1, "registered": 3})

    def test_unregistered_in_place_edit_fails(self):
        problems = self.problems(name_status=NAME_STATUS + "M\tMC1/App.swift\n")
        self.assertEqual(problems, ["differs from upstream but is not registered: M MC1/App.swift"])

    def test_stale_register_line_fails(self):
        problems = self.problems(register=REGISTER + "gone.swift\tM\treadme\n")
        self.assertEqual(problems, ["registered but no longer differs from upstream: gone.swift"])

    def test_wrong_status_fails(self):
        problems = self.problems(register=REGISTER.replace("README.md\tM", "README.md\tD"))
        self.assertEqual(problems, ["status is M, registered as D: README.md"])

    def test_unknown_key_fails_also_as_a_secondary_key(self):
        problems = self.problems(register=REGISTER.replace("theme-removal,readme", "theme-removal,not-a-key"))
        self.assertEqual(problems, ["unknown change key 'not-a-key': Theme/A.json"])

    def test_a_line_out_of_order_fails(self):
        # The order is checked by the script itself: a docs-only pull request skips this unit test in CI.
        swapped = REGISTER.replace("Theme/A.json\tR\ttheme-removal,readme\nTheme/Old.swift\tD\ttheme-removal\n",
                                   "Theme/Old.swift\tD\ttheme-removal\nTheme/A.json\tR\ttheme-removal,readme\n")
        self.assertEqual(self.problems(register=swapped),
                         ["line 4: out of order (the register is sorted by path): Theme/A.json"])

    def test_an_edited_upstream_string_table_fails_even_when_registered(self):
        path = "MC1/Resources/Localization/de.lproj/Settings.strings"
        problems = self.problems(name_status=f"M\t{path}\n" + NAME_STATUS,
                                 register=REGISTER.replace("README.md\t", f"{path}\tM\treadme\nREADME.md\t"))
        self.assertEqual(problems, [f"an upstream string table is edited, use a Mecon*.strings table: {path}"])

    def test_duplicate_and_malformed_lines_fail(self):
        problems = self.problems(register=REGISTER + "README.md\tM\treadme\nbroken line\n")
        self.assertEqual(len(problems), 2)


class Main(unittest.TestCase):
    def run_main(self, argv, register=REGISTER, name_status=NAME_STATUS):
        calls = []

        def git(pin, rev):
            calls.append((pin, rev))
            return name_status

        files = {delta.DOC: DOC, delta.REGISTER: register}
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = delta.main(argv, name_status=git, read_file=files.__getitem__)
        return code, out.getvalue(), calls

    def test_clean_run_compares_head_with_the_pin_and_prints_counts(self):
        code, out, calls = self.run_main([])
        self.assertEqual(code, 0)
        self.assertEqual(calls, [(PIN, "HEAD")])
        self.assertIn("modified 1, deleted 1, renamed 1, added 1, registered 3", out)

    def test_failing_run_lists_the_path_and_exits_1(self):
        code, out, _ = self.run_main(["abc"], name_status=NAME_STATUS + "M\tMC1/App.swift\n")
        self.assertEqual(code, 1)
        self.assertIn("MC1/App.swift", out)

    def test_the_counts_go_to_the_run_summary(self):
        with tempfile.TemporaryDirectory() as folder:
            path = os.path.join(folder, "summary.md")
            with mock.patch.dict(os.environ, {"GITHUB_STEP_SUMMARY": path}):
                self.run_main([])
            with open(path, encoding="utf-8") as f:
                text = f.read()
        self.assertIn("| modified | 1 |\n| deleted | 1 |\n| renamed | 1 |\n| added | 1 |", text)

    def test_print_pin_needs_no_git(self):
        code, out, calls = self.run_main(["--print-pin"])
        self.assertEqual((code, out, calls), (0, PIN + "\n", []))


class Repository(unittest.TestCase):
    def test_the_real_doc_has_a_pin_and_every_registered_key(self):
        doc = delta.read(delta.DOC)
        delta.read_pin(doc)
        entries, errors = delta.parse_register(delta.read(delta.REGISTER))
        self.assertEqual(errors, [])
        used = {key for _, keys in entries.values() for key in keys}
        self.assertEqual(used - delta.read_keys(doc), set())
        self.assertEqual(list(entries), sorted(entries))


if __name__ == "__main__":
    unittest.main()
