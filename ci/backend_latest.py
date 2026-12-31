#!/usr/bin/env python3
"""The mecon-backend ref the advisory Backend latest workflow runs the journey against.

Usage: backend_latest.py newest-release|pinned <backend repository URL> <ci.yml>

Prints `ref=<ref to fetch>` and `label=<what it is>` for $GITHUB_OUTPUT:
- newest-release: the highest vX.Y.Z tag of the repository, by number (the same choice as the
  contract drift check, MECONReaderAPI/scripts/contracts.py), as ref `refs/tags/vX.Y.Z`;
- pinned: the full commit of ci.yml's MECON_BACKEND_REF (the reader-journey job's pin), with
  the tag its comment names.
A ref it cannot establish is an error, so the job fails before any checkout.
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "MECONReaderAPI" / "scripts"))
from contracts import ContractError, newest_tag  # noqa: E402

PIN = re.compile(r"^\s*MECON_BACKEND_REF:[ \t]*([0-9a-f]{40})\b(?:[ \t]*#[ \t]*(\S+))?", re.MULTILINE)


def pinned(ci_yml: str) -> tuple[str, str]:
    """The one MECON_BACKEND_REF commit of ci.yml and its label."""
    pins = PIN.findall(ci_yml)
    if len({commit for commit, _ in pins}) != 1:
        raise ContractError(f"ci.yml must pin exactly one MECON_BACKEND_REF commit, found {len(pins)}")
    commit, tag = pins[0]
    return commit, f"{tag} pinned" if tag else "pinned"


def resolve(target: str, repo: str, ci_yml: str, newest=None) -> tuple[str, str]:
    if target == "newest-release":
        tag = (newest or newest_tag)(repo)
        return f"refs/tags/{tag}", f"{tag} (newest release)"
    if target == "pinned":
        return pinned(ci_yml)
    raise ContractError(f"unknown target {target!r}: use newest-release or pinned")


def main(argv: list[str]) -> int:
    if len(argv) != 3:
        print(__doc__.splitlines()[2], file=sys.stderr)
        return 2
    target, repo, ci_path = argv
    try:
        ref, label = resolve(target, repo, Path(ci_path).read_text(encoding="utf-8"))
    except (ContractError, OSError) as error:
        print(f"::error title=backend latest::{error}", file=sys.stderr)
        return 1
    print(f"ref={ref}")
    print(f"label={label}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
