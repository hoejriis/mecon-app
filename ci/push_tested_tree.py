#!/usr/bin/env python3
"""Decide whether a push to `main` repeats a tree its pull request's run already tested.

The `changes` job of ci.yml runs this on a push to `main`. A squash merge of a pull request
whose branch was up to date with `main` produces a commit with exactly the tree that pull
request's last run tested. Repeating the Mac and reader jobs on it adds no information and
holds the single Mac runner for the next pull request.

It answers `tested=true` only when all of these hold:

- the pushed commit's subject ends in `(#N)`, the squash subject of pull request N;
- the forge reports pull request N as merged, with this commit as its merge commit;
- the pull request's head commit has exactly the pushed commit's tree;
- the head's newest `ci / gate (pull_request)` status is success.

Anything else, including an API or git error, answers `tested=false`, and every job runs as
before. The answer goes to $GITHUB_OUTPUT (stdout when unset); the script exits 0 either way,
so a failed check never turns the gate red, it only makes the run do more.

Usage: push_tested_tree.py <commit>
Reads GITHUB_SERVER_URL and GITHUB_REPOSITORY; uses the public API, no credential.
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import sys
import urllib.request
from pathlib import Path
from typing import Callable

sys.path.insert(0, str(Path(__file__).resolve().parent))
from testflight_gate import fetch_statuses  # noqa: E402

SQUASH_SUBJECT = re.compile(r"\(#(\d+)\)\s*$")
PR_GATE = "ci / gate (pull_request)"
FULL_SHA = re.compile(r"^[0-9a-f]{40}$")


def pr_number(subject: str) -> int | None:
    match = SQUASH_SUBJECT.search(subject)
    return int(match.group(1)) if match else None


def pr_gate_status(statuses: list[dict]) -> str | None:
    """The newest `ci / gate (pull_request)` state (highest id), or None when there is none."""
    rows = [row for row in statuses if row.get("context") == PR_GATE]
    if not rows:
        return None
    newest = max(rows, key=lambda row: row.get("id", 0))
    return newest.get("status") or newest.get("state")


def decide(commit: str, subject: str, tree_of: Callable[[str], str], fetch_pull: Callable[[int], dict],
           fetch_head: Callable[[int], str], statuses_of: Callable[[str], list[dict]]) -> tuple[bool, str]:
    """Return (tested, reason). Every failure to establish a fact answers False."""
    number = pr_number(subject)
    if number is None:
        return False, "the commit subject names no pull request"
    try:
        pull = fetch_pull(number)
        if not pull.get("merged"):
            return False, f"pull request {number} is not merged"
        if pull.get("merge_commit_sha") != commit:
            return False, f"pull request {number} was not merged as this commit"
        head = (pull.get("head") or {}).get("sha") or ""
        if not FULL_SHA.match(head):
            return False, f"pull request {number} has no head commit"
        if fetch_head(number) != head:
            return False, f"pull request {number}'s head ref is not its head commit"
        if tree_of(head) != tree_of(commit):
            return False, f"the tree differs from pull request {number}'s tested head"
        state = pr_gate_status(statuses_of(head))
    except (OSError, ValueError, KeyError, TypeError, subprocess.CalledProcessError) as error:
        return False, f"could not establish it: {error}"
    if state != "success":
        return False, f"pull request {number}'s head gate is {state or 'missing'}"
    return True, f"same tree as pull request {number}'s head {head[:10]}, whose gate passed"


def git(*args: str) -> str:
    return subprocess.run(["git", *args], check=True, capture_output=True, text=True, timeout=120).stdout.strip()


def main(argv: list[str]) -> int:
    commit = argv[0] if argv else ""
    server = os.environ.get("GITHUB_SERVER_URL", "").rstrip("/")
    repo = os.environ.get("GITHUB_REPOSITORY", "")

    def fetch_pull(number: int) -> dict:
        with urllib.request.urlopen(f"{server}/api/v1/repos/{repo}/pulls/{number}", timeout=30) as response:
            return json.load(response)

    def fetch_head(number: int) -> str:
        git("fetch", "-q", "--no-tags", "--depth=1", "origin", f"refs/pull/{number}/head")
        return git("rev-parse", "FETCH_HEAD")

    if not FULL_SHA.match(commit) or not (server and repo):
        tested, reason = False, "no full commit id, GITHUB_SERVER_URL or GITHUB_REPOSITORY"
    else:
        try:
            subject = git("log", "-1", "--format=%s", commit)
        except (OSError, subprocess.CalledProcessError) as error:
            subject = ""
            print(f"could not read the commit subject: {error}")
        tested, reason = decide(commit, subject, lambda sha: git("rev-parse", f"{sha}^{{tree}}"), fetch_pull,
                                fetch_head, lambda sha: fetch_statuses(server, repo, sha))
    with open(os.environ.get("GITHUB_OUTPUT") or "/dev/stdout", "a", encoding="utf-8") as out:
        out.write(f"tested={'true' if tested else 'false'}\n")
    print(f"::notice title=tested tree::{'skip the Mac and reader jobs' if tested else 'run every job'}: {reason}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
