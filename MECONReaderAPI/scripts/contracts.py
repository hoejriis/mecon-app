#!/usr/bin/env python3
"""The vendored mecon-backend contracts and their one pin, `MECONReaderAPI/Contract/PIN.md`.

    contracts.py sync vX.Y.Z   re-vendor all three contracts from that backend release tag and rewrite PIN.md
    contracts.py check         fail unless the vendored copy and PIN.md are exactly what the pinned tag gives
    contracts.py drift         compare the vendored copy with the backend's newest release tag; with --repo, a
                               difference opens or updates one Issue (advisory: a difference is not a failure)

SOURCE_REPO may name another clone or URL of mecon-backend. Needs git; standard library only.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import urllib.parse
import urllib.request
from pathlib import Path

CONTRACT = Path(__file__).resolve().parent.parent / "Contract"
SOURCE_REPO = "https://git.deimos.dk/hoejriis/mecon-backend.git"
RELEASE_TAG = re.compile(r"v(\d+)\.(\d+)\.(\d+)")
TITLE = "Contracts: the vendored copy differs from the newest backend release"

# (directory under Contract/, path in mecon-backend, the paths vendored from it (empty: all), the file and pattern of
# its version). Of the Reader API's replayable cases only the lease and native-coverage groups are replayed here.
CONTRACTS = (
    ("reader-api-v1", "contracts/reader-api/v1",
     ("openapi.yaml", "fixtures", "cases/leases.json", "cases/native.json", "packet-hash-vectors.json"),
     "openapi.yaml", r"^  version: *(\S+)"),
    ("coverage-ingestion-v1", "contracts/coverage-ingestion/v1", (), "openapi.yaml", r"^  version: *(\S+)"),
    ("endpoint-discovery-v1", "contracts/endpoint-discovery/v1", (), "profile.json", r'^ *"version": *"([^"]+)"'),
)
Files = dict  # path under Contract/ -> bytes


class ContractError(Exception):
    """A message for the person who ran the command."""


# -- the backend's release tags ------------------------------------------------------------------------------------------

def git(*args: str) -> str:
    done = subprocess.run(["git", *args], capture_output=True, text=True, check=False)
    if done.returncode != 0:
        raise ContractError(f"git {args[0] if args[0] != '-C' else args[2]} failed: {done.stderr.strip()}")
    return done.stdout


def newest_tag(repo: str) -> str:
    """The highest vX.Y.Z tag, by number and not by name (v0.9.10 is newer than v0.9.9)."""
    names = (line.split("refs/tags/", 1)[1] for line in git("ls-remote", "--tags", "--refs", repo).splitlines())
    releases = [(tuple(map(int, m.groups())), m.group()) for m in map(RELEASE_TAG.fullmatch, names) if m]
    if not releases:
        raise ContractError(f"{repo} has no release tag")
    return max(releases)[1]


def fetch(repo: str, tag: str) -> tuple[str, Files]:
    """The tag's commit and the files this package vendors from it."""
    if not RELEASE_TAG.fullmatch(tag):
        raise ContractError(f"not a release tag (vX.Y.Z): {tag}")
    files: Files = {}
    with tempfile.TemporaryDirectory() as work:
        git("-C", work, "init", "-q")
        git("-C", work, "fetch", "-q", "--depth", "1", repo, f"refs/tags/{tag}")
        commit = git("-C", work, "rev-parse", "FETCH_HEAD^{commit}").strip()
        for directory, source, parts, _, _ in CONTRACTS:
            git("-C", work, "checkout", "-q", commit, "--", *([f"{source}/{p}" for p in parts] or [source]))
            root = Path(work, source)
            files.update({f"{directory}/{p.relative_to(root).as_posix()}": p.read_bytes()
                          for p in root.rglob("*") if p.is_file()})
    return commit, files


# -- the vendored copy and its pin ---------------------------------------------------------------------------------------

def vendored() -> Files:
    return {p.relative_to(CONTRACT).as_posix(): p.read_bytes()
            for directory, *_ in CONTRACTS for p in (CONTRACT / directory).rglob("*") if p.is_file()}


def version_of(files: Files, directory: str, name: str, pattern: str) -> str:
    found = re.search(pattern, files[f"{directory}/{name}"].decode(), re.MULTILINE)
    if found is None:
        raise ContractError(f"{directory}/{name} names no version")
    return found.group(1)


def render_pin(tag: str, commit: str, files: Files) -> str:
    rows = "\n".join(
        f"| `{directory}/` | `{source}/` ({', '.join(f'`{p}`' for p in parts) or 'the whole directory'}) "
        f"| `{version_of(files, directory, name, pattern)}` |"
        for directory, source, parts, name, pattern in CONTRACTS)
    sums = "\n".join(f"{hashlib.sha256(files[p]).hexdigest()}  {p}" for p in sorted(files))
    return f"""# Pinned mecon-backend contracts

The three contracts vendored in this directory come from one mecon-backend release. Do not edit them or this file
by hand: `MECONReaderAPI/scripts/contracts.py` writes both, and CI compares them with the release.

- Source repository: https://github.com/hoejriis/mecon-backend (GitHub mirror)
- Release tag: `{tag}`
- Commit: `{commit}`

| Contract | Source | Version |
| --- | --- | --- |
{rows}

## Updating

Run `MECONReaderAPI/scripts/contracts.py sync vX.Y.Z` with a newer release tag. It replaces the three directories and
rewrites this file. Then set `ReaderContract.version` to the new `info.version`, run `MECONReaderClient/generate.sh` for the
generated client and reference and `swift test --package-path MECONReaderAPI`, review the diff and record any new
compatibility gaps in `MECONReaderAPI/COMPATIBILITY.md`.

## Checksums (sha256)

```
{sums}
```
"""


def read_pin() -> tuple[str, str, str]:
    text = (CONTRACT / "PIN.md").read_text(encoding="utf-8")
    tag = re.search(r"^- Release tag: `([^`]+)`$", text, re.MULTILINE)
    commit = re.search(r"^- Commit: `([0-9a-f]{40})`$", text, re.MULTILINE)
    if tag is None or commit is None:
        raise ContractError("PIN.md names no release tag or no commit")
    return text, tag.group(1), commit.group(1)


def sync(repo: str, tag: str) -> str:
    commit, files = fetch(repo, tag)
    pin = render_pin(tag, commit, files)  # before anything is replaced: a contract without a version stops here
    for directory, *_ in CONTRACTS:
        shutil.rmtree(CONTRACT / directory, ignore_errors=True)
    for path, data in files.items():
        target = CONTRACT / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(data)
    (CONTRACT / "PIN.md").write_text(pin, encoding="utf-8")
    return commit


def check(repo: str) -> list[str]:
    """Every way the vendored copy or its pin is not what the pinned tag gives."""
    text, tag, pinned = read_pin()
    commit, files = fetch(repo, tag)
    if commit != pinned:
        return [f"PIN.md: {tag} is commit {commit}, not {pinned}"]
    held = vendored()
    wrong = [f"{p}: {'not in' if p not in files else 'missing here, but in' if p not in held else 'differs from'} {tag}"
             for p in sorted(held.keys() | files.keys()) if held.get(p) != files.get(p)]
    if not wrong and text != render_pin(tag, commit, files):
        wrong.append(f"PIN.md: not what `contracts.py sync {tag}` writes")
    return wrong


# -- what changed ----------------------------------------------------------------------------------------------------------

def openapi_parts(text: str) -> dict[str, str]:
    """An OpenAPI document cut into its operations, components and other top-level parts, by indentation: the contracts
    are written with two spaces a level. A YAML parser is not in the standard library."""
    parts: dict[str, list[str]] = {}
    top = second = ""
    label = ""
    for line in text.splitlines():
        indent = len(line) - len(line.lstrip(" "))
        key = re.match(r" *(\"[^\"]+\"|'[^']+'|[^\s#][^:]*):(?:\s|$)", line)
        nested = top in ("paths", "components")
        if line.strip() and not line.lstrip().startswith("#") and key:
            name = key.group(1).strip("\"'")
            if indent == 0:
                top, second = name, ""
                label = "" if name in ("paths", "components") else name  # these two only hold others
            elif indent == 2 and nested:
                second, label = name, ""
            elif indent == 4 and nested:
                label = f"{name.upper()} {second}" if top == "paths" else f"{second} {name}"
        elif line.lstrip().startswith("#") and indent <= (4 if nested else 0):
            continue  # a comment between two parts belongs to neither
        if label and line.strip():
            parts.setdefault(label, []).append(line.rstrip())
    return {k: "\n".join(v) for k, v in parts.items()}


def json_parts(data: bytes) -> dict[str, object]:
    """A JSON file's named parts: the cases of a case file, the definitions of a schema; empty for any other."""
    root = json.loads(data)
    if not isinstance(root, dict):
        return {}
    cases = root.get("cases")
    if isinstance(cases, list) and all(isinstance(c, dict) and "id" in c for c in cases):
        return {f"case {c['id']}": c for c in cases}
    definitions = root.get("$defs")
    return {f"definition {k}": v for k, v in definitions.items()} if isinstance(definitions, dict) else {}


def parts_of(path: str, data: bytes) -> dict:
    if path.endswith("openapi.yaml"):
        return openapi_parts(data.decode())
    return json_parts(data) if path.endswith(".json") else {}


def operation_id(part: str) -> str:
    found = re.search(r"^      operationId: *(\S+)", part, re.MULTILINE)
    return f" (`{found.group(1)}`)" if found else ""


def differences(old: Files, new: Files) -> list[str]:
    """One line per changed file, and under it one per changed operation, schema, definition or case."""
    out = []
    for path in sorted(old.keys() | new.keys()):
        before, after = old.get(path), new.get(path)
        if before == after:
            continue
        verb = "added" if before is None else "removed" if after is None else "changed"
        out.append(f"- `{path}`: {verb}")
        if before is None or after is None:
            continue
        was, now = parts_of(path, before), parts_of(path, after)
        for name in sorted(was.keys() | now.keys()):
            if was.get(name) != now.get(name):
                verb = "added" if name not in was else "removed" if name not in now else "changed"
                text = now.get(name, was.get(name))
                out.append(f"  - {verb}: `{name}`{operation_id(text) if isinstance(text, str) else ''}")
    return out


# -- the Issue -------------------------------------------------------------------------------------------------------------

def compose(pinned: str, newest: str, lines: list[str]) -> str:
    if not lines:
        return (f"The contracts vendored from mecon-backend `{pinned}` are the same as those of its newest release, "
                f"`{newest}`. Nothing is left to do here.\n")
    return f"""The contracts vendored under `MECONReaderAPI/Contract/` come from mecon-backend `{pinned}`. They differ from those of its newest release, `{newest}`:

{chr(10).join(lines)}

An operation is listed when its own text changed; a change in a schema it uses is listed under that schema.

To take the newer contracts, run `MECONReaderAPI/scripts/contracts.py sync {newest}`, then the package tests, and review the diff. The nightly contract check keeps this text up to date; it blocks nothing.
"""


def make_api(base: str, token: str):
    def api(method: str, path: str, body: dict | None = None):
        request = urllib.request.Request(
            base.rstrip("/") + path, data=None if body is None else json.dumps(body).encode(), method=method,
            headers={"Authorization": f"token {token}", "Accept": "application/json", "Content-Type": "application/json"})
        with urllib.request.urlopen(request, timeout=30) as response:
            raw = response.read()
        return json.loads(raw) if raw else None
    return api


def report(api, repo: str, body: str, differs: bool) -> str:
    """One open Issue with the title at a time: opened on a difference, its text replaced when it says something else.
    It is never closed here: a person closes it with the change that takes the newer contracts."""
    query = urllib.parse.quote(TITLE)
    found = api("GET", f"/repos/{repo}/issues?state=open&type=issues&q={query}&limit=50") or []
    same = sorted((i for i in found if i.get("title") == TITLE), key=lambda i: i["number"])
    if not same:
        if not differs:
            return "no difference, no open Issue"
        return f"opened Issue {api('POST', f'/repos/{repo}/issues', {'title': TITLE, 'body': body})['number']}"
    number = same[0]["number"]
    if (same[0].get("body") or "").strip() == body.strip():
        return f"Issue {number} already says this"
    api("PATCH", f"/repos/{repo}/issues/{number}", {"body": body})
    return f"updated Issue {number}"


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=(__doc__ or "").splitlines()[0])
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("sync").add_argument("tag")
    commands.add_parser("check")
    drift = commands.add_parser("drift")
    drift.add_argument("--repo", help="owner/name whose Issue reports a difference; without it, only print")
    drift.add_argument("--api", default="https://git.deimos.dk/api/v1", help="the forge's API; the token is GH_TOKEN")
    args = parser.parse_args(argv)
    source = os.environ.get("SOURCE_REPO") or SOURCE_REPO
    try:
        if args.command == "sync":
            print(f"pinned {args.tag} ({sync(source, args.tag)})")
        elif args.command == "check":
            wrong = check(source)
            print("\n".join(wrong) or f"the vendored contracts are those of {read_pin()[1]}")
            return 1 if wrong else 0
        else:
            _, pinned, _ = read_pin()
            newest = newest_tag(source)
            lines = differences(vendored(), fetch(source, newest)[1])
            body = compose(pinned, newest, lines)
            print(body)
            if args.repo:
                print(report(make_api(args.api, os.environ["GH_TOKEN"]), args.repo, body, bool(lines)))
    except ContractError as error:
        print(error, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
