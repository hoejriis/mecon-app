#!/usr/bin/env python3
"""Tests of ci/check_reader_client_generated.py, on made-up trees and on this repository."""

import os
import pathlib
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import check_reader_client_generated as check  # noqa: E402

ROOT = pathlib.Path(__file__).resolve().parent.parent

MODEL = "public struct Device: ReaderAPIAnswer, Sendable {}\n"


def allowed_tree():
    """Sources that use every allowlist entry once."""
    files = {"Models.swift": MODEL}
    for name, kind in check.ALLOWED_DECODES:
        files[name] = files.get(name, "") + f"let a = try JSONDecoder().decode({kind}.self, from: data)\n"
    for name, path in check.ALLOWED_PATHS:
        files[name] = files.get(name, "") + f'let p = "{path}"\n'
    return files


class Check(unittest.TestCase):
    def problems(self, changes):
        files = allowed_tree()
        for name, text in changes.items():
            files[name] = files.get(name, "") + text
        with tempfile.TemporaryDirectory() as root:
            for name, text in files.items():
                path = pathlib.Path(root, check.SOURCES, name)
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(text, encoding="utf-8")
            return check.problems(root)

    def assert_one(self, changes, words):
        found = self.problems(changes)
        self.assertEqual(len(found), 1, found)
        self.assertIn(words, found[0])

    def test_this_repository_passes(self):
        self.assertEqual(check.problems(ROOT), [])

    def test_the_allowlisted_uses_pass(self):
        self.assertEqual(self.problems({}), [])

    def test_a_model_decoded_by_hand_fails_also_in_a_local_area(self):
        for name in ("Client.swift", "Lease/LeaseClient.swift"):
            for kind in ("Device", "[Device]", "Components.Schemas.Device"):
                self.assert_one({name: f"let d = try decoder.decode(\n  {kind}.self,\n  from: data)\n"}, f"{name}:1: decodes {kind}")

    def test_any_other_type_fails_outside_the_local_areas(self):
        decode = "let d = try JSONDecoder().decode(HandWritten.self, from: data)\n"
        self.assert_one({"Client.swift": decode}, "decodes HandWritten")
        self.assertEqual(self.problems({"OfflineCache/Store.swift": decode}), [])

    def test_json_serialization_fails_outside_the_local_areas(self):
        self.assert_one({"Client.swift": "let o = try JSONSerialization.jsonObject(with: data)\n"}, "JSONSerialization")

    def test_an_allowlisted_type_in_another_file_fails(self):
        self.assert_one({"Client.swift": "try JSONDecoder().decode(Components.Schemas._Error.self, from: data)\n"}, "Client.swift:1")

    def test_a_path_built_by_hand_fails(self):
        self.assert_one({"Client.swift": 'let u = origin + "/api/reader/v1/devices"\n'}, "builds a Reader API path")
        self.assert_one({"EndpointDiscovery/Transport.swift": 'get("/api/reader/v1/session")\n'}, "builds a Reader API path")

    def test_comments_are_not_read_and_a_url_in_a_string_does_not_start_one(self):
        comments = '/// "/api/reader/v1/devices"\n/* decoder.decode(Device.self, from: data) */\n'
        self.assertEqual(self.problems({"Client.swift": comments}), [])
        self.assert_one({"Client.swift": 'let u = "https://x.invalid/api/reader/v1/devices"\n'}, "builds a Reader API path")

    def test_the_coverage_contracts_models_are_not_reader_api_types(self):
        text = ("import MECONCoverageClient\nextension UploadResult: ReaderAPIAnswer {}\n"
                "let r = try JSONDecoder().decode(UploadResult.self, from: data)\n")
        self.assertEqual(self.problems({"Coverage/Upload.swift": text}), [])

    def test_an_allowlist_entry_nothing_uses_fails(self):
        files = allowed_tree()
        files["EventStreamRunner.swift"] = "\n"
        with tempfile.TemporaryDirectory() as root:
            for name, text in files.items():
                path = pathlib.Path(root, check.SOURCES, name)
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(text, encoding="utf-8")
            found = check.problems(root)
        self.assertEqual(len(found), 1, found)
        self.assertIn("no longer there", found[0])

    def test_no_sources_fails(self):
        with tempfile.TemporaryDirectory() as root:
            self.assertTrue(check.problems(root))


if __name__ == "__main__":
    unittest.main()
