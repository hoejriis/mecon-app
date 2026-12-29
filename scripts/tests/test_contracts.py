"""The vendored contracts' tool: one pin for all three, an edit is caught, and a newer release is reported once.

The backend is a small git repository made here; nothing reaches the network.
"""

import contextlib
import importlib.util
import io
import json
import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("contracts", ROOT / "MECONReaderAPI" / "scripts" / "contracts.py")
C = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(C)

OPENAPI = """# a comment
openapi: 3.1.0
info:
  version: 1.0.0-draft.1
  description: |
    paths:
      /not/a/path:
paths:
  /things:
    get:
      operationId: listThings
      responses: {"200": {$ref: '#/components/responses/Things'}}
    # about the post
    post:
      operationId: makeThing
  "/things/{id}":
    parameters: []
    get:
      operationId: getThing
components:
  schemas:
    Thing:
      type: object
    Other:
      type: string
"""


def run(*args, cwd):
    env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_SYSTEM": os.devnull}
    return subprocess.run(args, cwd=cwd, check=True, capture_output=True, text=True, env=env).stdout.strip()


class Backend:
    """A stand-in for mecon-backend with the three contracts and their releases."""

    def __init__(self, path):
        self.path = Path(path)
        run("git", "init", "-q", ".", cwd=path)
        self.write("contracts/reader-api/v1/openapi.yaml", OPENAPI)
        self.write("contracts/reader-api/v1/fixtures/one.json", "{}")
        self.write("contracts/reader-api/v1/cases/leases.json", json.dumps({"cases": [{"id": "l-1"}]}))
        self.write("contracts/reader-api/v1/cases/native.json", "{}")
        self.write("contracts/reader-api/v1/cases/session.json", "{}")  # not one this package replays
        self.write("contracts/reader-api/v1/packet-hash-vectors.json", "{}")
        self.write("contracts/coverage-ingestion/v1/openapi.yaml", OPENAPI)
        self.write("contracts/endpoint-discovery/v1/profile.json", '{\n  "version": "1.0.0-draft.5"\n}\n')
        self.write("contracts/endpoint-discovery/v1/schemas/a.schema.json", json.dumps({"$defs": {"key": {"type": "string"}}}))

    def write(self, name, text):
        target = self.path / name
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text, encoding="utf-8")

    def release(self, tag):
        run("git", "add", "-A", cwd=self.path)
        run("git", "-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "-q", "--allow-empty", "-m", tag, cwd=self.path)
        run("git", "tag", "-f", tag, cwd=self.path)
        return run("git", "rev-parse", "HEAD", cwd=self.path)


class Forge:
    """The Issues of one repository, as the forge's API gives them."""

    def __init__(self, issues=()):
        self.issues = [dict(i) for i in issues]
        self.writes = []

    def __call__(self, method, path, body=None):
        if method == "GET":
            return [i for i in self.issues if i["state"] == "open"]
        self.writes.append((method, path))
        if method == "POST":
            self.issues.append({"number": len(self.issues) + 1, "state": "open", **body})
            return self.issues[-1]
        issue = next(i for i in self.issues if path.endswith(f"/{i['number']}"))
        issue.update(body)
        return issue


class ContractsTool(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        source, self.contract = Path(work.name, "backend"), Path(work.name, "Contract")
        source.mkdir()
        self.contract.mkdir()
        self.backend, self.source = Backend(source), str(source)
        self.commit = self.backend.release("v0.9.9")
        patches = (mock.patch.object(C, "CONTRACT", self.contract), mock.patch.dict(os.environ, {"SOURCE_REPO": self.source}))
        for patch in patches:
            patch.start()
            self.addCleanup(patch.stop)
        C.sync(self.source, "v0.9.9")

    def main(self, *args):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = C.main(list(args))
        return code, out.getvalue() + err.getvalue()

    # -- sync --

    def test_sync_takes_all_three_from_one_tag_and_names_one_commit(self):
        pin = (self.contract / "PIN.md").read_text(encoding="utf-8")
        self.assertIn("- Release tag: `v0.9.9`\n", pin)
        self.assertEqual(re.findall(r"\b[0-9a-f]{40}\b", pin), [self.commit])
        self.assertEqual({p.split("/")[0] for p in C.vendored()}, {"reader-api-v1", "coverage-ingestion-v1", "endpoint-discovery-v1"})
        self.assertNotIn("reader-api-v1/cases/session.json", C.vendored())
        self.assertEqual(len(re.findall(r"^[0-9a-f]{64}  \S+$", pin, re.MULTILINE)), len(C.vendored()))

    def test_sync_drops_a_file_the_release_no_longer_has(self):
        (self.backend.path / "contracts/reader-api/v1/fixtures/one.json").rename(self.backend.path / "contracts/reader-api/v1/fixtures/two.json")
        self.backend.release("v0.9.10")
        self.assertEqual(self.main("sync", "v0.9.10")[0], 0)
        self.assertIn("reader-api-v1/fixtures/two.json", C.vendored())
        self.assertNotIn("reader-api-v1/fixtures/one.json", C.vendored())

    def test_sync_refuses_what_is_no_release_tag_and_replaces_nothing(self):
        before = C.vendored()
        for tag in ("main", self.commit, "v0.9", "v9.9.9", "--upload-pack=x"):
            with self.subTest(tag=tag), self.assertRaises(C.ContractError):
                C.sync(self.source, tag)
        self.assertEqual(C.vendored(), before)

    # -- check --

    def test_check_passes_on_what_sync_wrote_even_when_a_newer_release_exists(self):
        self.backend.write("contracts/reader-api/v1/openapi.yaml", OPENAPI + "# more\n")
        self.backend.release("v0.9.10")
        self.assertEqual(self.main("check"), (0, "the vendored contracts are those of v0.9.9\n"))

    def test_check_fails_on_an_edited_a_missing_and_an_added_file(self):
        (self.contract / "reader-api-v1/openapi.yaml").write_text("x", encoding="utf-8")
        (self.contract / "reader-api-v1/fixtures/one.json").unlink()
        (self.contract / "coverage-ingestion-v1/new.md").write_text("x", encoding="utf-8")
        code, out = self.main("check")
        self.assertEqual(code, 1)
        self.assertEqual(out.splitlines(), [
            "coverage-ingestion-v1/new.md: not in v0.9.9",
            "reader-api-v1/fixtures/one.json: missing here, but in v0.9.9",
            "reader-api-v1/openapi.yaml: differs from v0.9.9"])

    def test_check_fails_on_an_edit_whose_checksum_was_updated_with_it(self):
        # what the checksums alone cannot see: the file and its line in PIN.md changed together
        files = {**C.vendored(), "reader-api-v1/fixtures/one.json": b'{"edited": true}'}
        (self.contract / "reader-api-v1/fixtures/one.json").write_bytes(files["reader-api-v1/fixtures/one.json"])
        (self.contract / "PIN.md").write_text(C.render_pin("v0.9.9", self.commit, files), encoding="utf-8")
        self.assertEqual(self.main("check"), (1, "reader-api-v1/fixtures/one.json: differs from v0.9.9\n"))

    def test_check_fails_on_an_edited_pin_and_on_a_moved_tag(self):
        pin = self.contract / "PIN.md"
        text = pin.read_text(encoding="utf-8")
        pin.write_text(text.replace("## Updating", "## Edited"), encoding="utf-8")
        self.assertIn("PIN.md: not what", self.main("check")[1])
        pin.write_text(text, encoding="utf-8")
        moved = self.backend.release("v0.9.9")
        self.assertEqual(self.main("check"), (1, f"PIN.md: v0.9.9 is commit {moved}, not {self.commit}\n"))

    def test_check_fails_when_the_backend_cannot_be_read(self):
        with mock.patch.dict(os.environ, {"SOURCE_REPO": self.source + "-gone"}):
            self.assertEqual(self.main("check")[0], 1)

    # -- drift --

    def test_the_newest_release_is_the_highest_number(self):
        for tag in ("v0.9.10", "v0.9.2", "v1.0.0-rc1", "nightly"):
            self.backend.release(tag)
        self.assertEqual(C.newest_tag(self.source), "v0.9.10")

    def test_a_difference_names_the_changed_operations_schemas_cases_and_definitions(self):
        self.backend.write("contracts/reader-api/v1/openapi.yaml", OPENAPI
                           .replace("operationId: makeThing", "operationId: makeThing\n      deprecated: true")
                           .replace("      type: string", "      type: integer")
                           .replace("components:", "  /new:\n    delete:\n      operationId: dropAll\ncomponents:"))
        self.backend.write("contracts/coverage-ingestion/v1/openapi.yaml", OPENAPI.split('  "/things/{id}"')[0] + OPENAPI[OPENAPI.index("components:"):])
        self.backend.write("contracts/reader-api/v1/cases/leases.json", json.dumps({"cases": [{"id": "l-1", "x": 1}, {"id": "l-2"}]}))
        self.backend.write("contracts/reader-api/v1/cases/session.json", '{"not": "vendored"}')
        self.backend.write("contracts/endpoint-discovery/v1/schemas/a.schema.json", json.dumps({"$defs": {"key": {"type": "null"}}}))
        self.backend.release("v0.9.10")
        code, out = self.main("drift")
        self.assertEqual(code, 0)  # advisory
        self.assertEqual([line for line in out.splitlines() if line.lstrip().startswith("- ")], [
            "- `coverage-ingestion-v1/openapi.yaml`: changed",
            "  - removed: `GET /things/{id}` (`getThing`)",
            "  - removed: `PARAMETERS /things/{id}`",
            "- `endpoint-discovery-v1/schemas/a.schema.json`: changed",
            "  - changed: `definition key`",
            "- `reader-api-v1/cases/leases.json`: changed",
            "  - changed: `case l-1`",
            "  - added: `case l-2`",
            "- `reader-api-v1/openapi.yaml`: changed",
            "  - added: `DELETE /new` (`dropAll`)",
            "  - changed: `POST /things` (`makeThing`)",
            "  - changed: `schemas Other`"])

    def test_the_vendored_openapi_documents_are_cut_into_every_operation(self):
        for directory in ("reader-api-v1", "coverage-ingestion-v1"):
            text = (ROOT / "MECONReaderAPI" / "Contract" / directory / "openapi.yaml").read_text(encoding="utf-8")
            ids = re.findall(r"^ +operationId: *(\S+)", text, re.MULTILINE)
            found = [m for part in C.openapi_parts(text).values() for m in re.findall(r"^      operationId: *(\S+)", part, re.MULTILINE)]
            self.assertTrue(ids)
            self.assertEqual(found, ids)

    def report(self, forge, *lines):
        return C.report(forge, "o/r", C.compose("v0.9.9", "v0.9.10", list(lines)), bool(lines))

    def test_one_issue_is_opened_then_updated_and_never_closed(self):
        forge = Forge([{"number": 1, "state": "open", "title": "Contracts: something else", "body": ""}])
        self.assertEqual(self.report(forge), "no difference, no open Issue")
        self.assertEqual(self.report(forge, "- a"), "opened Issue 2")
        self.assertIn("- a", forge.issues[1]["body"])
        self.assertEqual(self.report(forge, "- a"), "Issue 2 already says this")
        self.assertEqual(self.report(forge, "- a", "- b"), "updated Issue 2")
        self.assertEqual(self.report(forge), "updated Issue 2")
        self.assertIn("Nothing is left to do", forge.issues[1]["body"])
        self.assertEqual(forge.writes, [("POST", "/repos/o/r/issues"), ("PATCH", "/repos/o/r/issues/2"), ("PATCH", "/repos/o/r/issues/2")])
        self.assertEqual([i["state"] for i in forge.issues], ["open", "open"])
        self.assertEqual(forge.issues[0]["body"], "")

    # -- the repository --

    def test_the_repository_has_one_pin_and_one_tool(self):
        contract = ROOT / "MECONReaderAPI" / "Contract"
        self.assertEqual([p.name for p in contract.iterdir() if p.is_file()], ["PIN.md"])
        self.assertEqual([p.name for p in (ROOT / "MECONReaderAPI" / "scripts").glob("*contract*")], ["contracts.py"])


if __name__ == "__main__":
    unittest.main()
