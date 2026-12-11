#!/usr/bin/env python3
"""Decide whether a pushed tag may become a signed TestFlight build.

The TestFlight workflow runs this before it reads any signing secret. It refuses, with a
reason, unless all of these hold:

- the ref is a release tag `refs/tags/vX.Y.Z`;
- every MARKETING_VERSION in project.yml is exactly X.Y.Z, so the build shows the tag's version;
- the tagged commit is on `main` (an ancestor of the fetched `origin/main`), so nothing that
  has not been merged is ever signed.

Usage: testflight_gate.py <ref> <commit> [--project project.yml] [--main origin/main]
Exit 0 and print the version on success; exit 1 with an ::error:: line otherwise.
"""

from __future__ import annotations

import argparse
import re
import subprocess
import sys

TAG = re.compile(r"^refs/tags/v(\d+\.\d+\.\d+)$")
MARKETING = re.compile(r"^\s*MARKETING_VERSION:\s*[\"']?([^\"'\s#]+)", re.MULTILINE)


def marketing_versions(project_text: str) -> list[str]:
    return MARKETING.findall(project_text)


def on_main(commit: str, main_ref: str) -> bool:
    return subprocess.run(["git", "merge-base", "--is-ancestor", commit, main_ref], capture_output=True).returncode == 0


def check(ref: str, commit: str, project_text: str, is_on_main) -> tuple[str | None, str | None]:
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
    return version, None


def main(argv: list[str]) -> int:
    p = argparse.ArgumentParser(prog="testflight_gate.py")
    p.add_argument("ref")
    p.add_argument("commit")
    p.add_argument("--project", default="project.yml")
    p.add_argument("--main", default="origin/main")
    a = p.parse_args(argv)
    with open(a.project, encoding="utf-8") as f:
        text = f.read()
    version, reason = check(a.ref, a.commit, text, lambda c: on_main(c, a.main))
    if reason:
        print(f"::error title=TestFlight gate::{reason}")
        return 1
    print(version)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
