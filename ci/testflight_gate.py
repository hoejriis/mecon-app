#!/usr/bin/env python3
"""Decide whether a pushed tag may become a signed TestFlight build.

The TestFlight workflow runs this before it reads any signing secret. It refuses, with a
reason, unless all of these hold:

- the ref is a release tag `refs/tags/vX.Y.Z`;
- every MARKETING_VERSION in project.yml is exactly X.Y.Z, so the build shows the tag's version;
- the tagged commit is on `main` (an ancestor of the fetched `origin/main`), so nothing that
  has not been merged is ever signed;
- the tagged commit has a successful `ci / gate` commit status, so nothing that did not pass
  CI is ever signed. The statuses are read anonymously from the forge's API (the repository is
  public): `$GITHUB_SERVER_URL/api/v1/repos/$GITHUB_REPOSITORY/commits/<sha>/statuses`.

Usage: testflight_gate.py <ref> <commit> [--project project.yml] [--main origin/main]
                          [--statuses-file statuses.json]
`--statuses-file` reads the status list from a file instead of the API (tests).
Exit 0 and print the version on success; exit 1 with an ::error:: line otherwise.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import urllib.request

TAG = re.compile(r"^refs/tags/v(\d+\.\d+\.\d+)$")
MARKETING = re.compile(r"^\s*MARKETING_VERSION:\s*[\"']?([^\"'\s#]+)", re.MULTILINE)


def marketing_versions(project_text: str) -> list[str]:
    return MARKETING.findall(project_text)


def on_main(commit: str, main_ref: str) -> bool:
    return subprocess.run(["git", "merge-base", "--is-ancestor", commit, main_ref], capture_output=True).returncode == 0


GATE_PREFIX = "ci / gate"
# Exactly the gate job's contexts, one per event; a job such as `ci / gatekeeper` never counts.
GATE_CONTEXT = re.compile(r"^ci / gate \((push|pull_request)\)$")
PAGE = 50
MAX_PAGES = 20


def gate_status(statuses: list[dict]) -> str | None:
    """Why the commit has no passing `ci / gate` status, or None when it has one.

    The list holds every status ever posted, so old "pending" rows stay in it: only the newest
    row per context (highest id) counts. Every context named `ci / gate ...` (one per event, for
    example pull_request and push) must be at success, and at least one must exist.
    """
    newest: dict[str, dict] = {}
    for row in statuses:
        context = row.get("context") or ""
        if not GATE_CONTEXT.match(context):
            continue
        if context not in newest or row.get("id", 0) > newest[context].get("id", 0):
            newest[context] = row
    if not newest:
        return f"no `{GATE_PREFIX}` commit status on this commit"
    bad = sorted(f"{c} is {r.get('status') or r.get('state') or 'unknown'}" for c, r in newest.items()
                 if (r.get("status") or r.get("state")) != "success")
    return "; ".join(bad) if bad else None


def fetch_statuses(server: str, repo: str, commit: str, opener=urllib.request.urlopen) -> list[dict]:
    """Every status of a commit, page by page, from the public API (no credential).

    Reads until a page comes back empty, so a server that caps the page size below `PAGE`
    cannot end the read early; more than `MAX_PAGES` pages is refused rather than truncated.
    """
    rows: list[dict] = []
    for page in range(1, MAX_PAGES + 1):
        url = f"{server.rstrip('/')}/api/v1/repos/{repo}/commits/{commit}/statuses?limit={PAGE}&page={page}"
        with opener(url, timeout=30) as resp:
            batch = json.load(resp)
        if not isinstance(batch, list):
            raise ValueError("the statuses response is not a list")
        if not batch:
            return rows
        rows.extend(batch)
    raise ValueError(f"more than {MAX_PAGES} pages of statuses; refusing a partial read")

def check(ref: str, commit: str, project_text: str, is_on_main, gate=None) -> tuple[str | None, str | None]:
    """(version, None) when the tag may be built, else (None, reason)."""
    m = TAG.match(ref)
    if not m:
        return None, f"{ref} is not a release tag refs/tags/vX.Y.Z"
    version = m.group(1)
    found = marketing_versions(project_text)
    if not found:
        return None, "project.yml has no MARKETING_VERSION"
    wrong = sorted({v for v in found if v != version})
    if wrong:
        return None, f"tag v{version} but project.yml MARKETING_VERSION is {', '.join(wrong)}"
    if not is_on_main(commit):
        return None, f"{commit[:12]} is not on main"
    if gate is not None:
        why = gate()
        if why:
            return None, f"{commit[:12]} did not pass CI: {why}"
    return version, None


def main(argv: list[str]) -> int:
    p = argparse.ArgumentParser(prog="testflight_gate.py")
    p.add_argument("ref")
    p.add_argument("commit")
    p.add_argument("--project", default="project.yml")
    p.add_argument("--main", default="origin/main")
    p.add_argument("--statuses-file")
    a = p.parse_args(argv)
    with open(a.project, encoding="utf-8") as f:
        text = f.read()

    def gate() -> str | None:
        try:
            if a.statuses_file:
                with open(a.statuses_file, encoding="utf-8") as f:
                    return gate_status(json.load(f))
            server, repo = os.environ.get("GITHUB_SERVER_URL"), os.environ.get("GITHUB_REPOSITORY")
            if not server or not repo:
                return "GITHUB_SERVER_URL and GITHUB_REPOSITORY are not set, so the commit statuses cannot be read"
            return gate_status(fetch_statuses(server, repo, a.commit))
        except (OSError, ValueError) as e:  # network, HTTP and JSON errors all refuse
            return f"the commit statuses could not be read ({type(e).__name__}: {e})"

    version, reason = check(a.ref, a.commit, text, lambda c: on_main(c, a.main), gate)
    if reason:
        print(f"::error title=TestFlight gate::{reason}")
        return 1
    print(version)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
