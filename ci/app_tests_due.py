#!/usr/bin/env python3
"""Decide whether this run of ci.yml runs the slow app suite (the `app-tests` job).

The `changes` job runs this on a pull request. The suite is due when:

- the pull request has the label `full-ci`; or
- some review of it is an approval of the head commit this run tests, by someone other than
  the pull request's author, official (one that counts towards the merge rule's required
  approvals), neither stale nor dismissed.

Any other event answers true. On a pull request, anything that cannot be established (an
unreadable event payload or review list) answers false with a warning: the suite does not
run, the gate stays red, and the author retries.

The answer goes to $GITHUB_OUTPUT (stdout when unset) as `due=true` or `due=false`, the reason
to stderr; the script exits 0 either way.

Reads GITHUB_EVENT_NAME, GITHUB_EVENT_PATH, GITHUB_SERVER_URL and GITHUB_REPOSITORY. The
reviews are read without a credential, which works only while the repository is public. If it
becomes private, the step in ci.yml must pass the job token as FORGE_TOKEN, which is sent when set.
"""

from __future__ import annotations

import json
import os
import sys
import urllib.request
from typing import Callable

FULL_CI_LABEL = "full-ci"
MAX_PAGES = 20


def approves(review: dict, head: str, author: str) -> bool:
    """Whether this review is a standing, official approval of `head` by someone other than `author`."""
    login = (review.get("user") or {}).get("login")
    return (review.get("state") == "APPROVED" and review.get("commit_id") == head
            and review.get("official") is True and review.get("stale") is False and review.get("dismissed") is False
            and bool(login) and login.lower() != author.lower())


def decide(event: str, payload: dict, fetch_reviews: Callable[[int], list]) -> tuple[bool, str]:
    """Return (due, reason). On a pull request every failure to establish a fact answers False."""
    if event != "pull_request":
        return True, f"a {event or 'non-pull-request'} event always runs it"
    try:
        pull = payload["pull_request"]
        if any(label.get("name") == FULL_CI_LABEL for label in pull.get("labels") or []):
            return True, f"the pull request has the label {FULL_CI_LABEL}"
        number, head, author = int(pull["number"]), pull["head"]["sha"], pull["user"]["login"]
        if not head or not author:
            raise ValueError("no head commit or author in the event payload")
        for review in fetch_reviews(number):
            if approves(review, head, author):
                return True, f"{review['user']['login']} approved the head {head[:10]}"
    except Exception as error:  # fail closed, whatever went wrong
        print(f"::warning title=app tests::could not read the approvals, so the app suite does not run: {error}")
        return False, "the approvals could not be established"
    return False, f"no approval of the head {head[:10]} and no label {FULL_CI_LABEL}"


def fetch_all_reviews(server: str, repo: str, number: int, token: str = "") -> list:
    """Every review of the pull request (the API answers in pages)."""
    reviews: list = []
    for page in range(1, MAX_PAGES + 1):
        request = urllib.request.Request(f"{server}/api/v1/repos/{repo}/pulls/{number}/reviews?page={page}&limit=50")
        if token:
            request.add_unredirected_header("Authorization", f"token {token}")
        with urllib.request.urlopen(request, timeout=30) as response:
            rows = json.load(response)
        if not isinstance(rows, list):
            raise ValueError("the review list is not a list")
        if not rows:
            return reviews
        reviews.extend(rows)
    raise ValueError(f"more than {MAX_PAGES} pages of reviews")


def main() -> int:
    event = os.environ.get("GITHUB_EVENT_NAME", "")
    server = os.environ.get("GITHUB_SERVER_URL", "").rstrip("/")
    repo = os.environ.get("GITHUB_REPOSITORY", "")
    try:
        with open(os.environ.get("GITHUB_EVENT_PATH", ""), encoding="utf-8") as f:
            payload = json.load(f)
    except (OSError, ValueError) as error:
        payload = {}
        print(f"could not read the event payload: {error}", file=sys.stderr)
    token = os.environ.get("FORGE_TOKEN", "")
    due, reason = decide(event, payload, lambda number: fetch_all_reviews(server, repo, number, token))
    with open(os.environ.get("GITHUB_OUTPUT") or "/dev/stdout", "a", encoding="utf-8") as out:
        out.write(f"due={'true' if due else 'false'}\n")
    print(f"app suite {'due' if due else 'not due'}: {reason}", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
