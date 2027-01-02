#!/usr/bin/env python3
"""Tag a TestFlight release candidate from a green `main`, at most once per two hours.

The `release-candidate` job of ci.yml runs this after `gate` succeeded on a push to `main`.
It reads MARKETING_VERSION from project.yml and decides:

- skip when project.yml's MARKETING_VERSION values disagree or are missing (an error);
- skip when tag `v<version>` already exists: nothing unreleased, the version bump has not
  landed yet;
- skip when the pushed commit is no longer the tip of `main`: a newer commit's run decides,
  so an older build is never tagged after a newer one;
- skip when any release tag `vX.Y.Z` was created less than two hours ago; the next green
  push to `main` after the window picks the version up (there is no timer: a quiet `main`
  waits for its next push, and the tag then lands on that newer commit);
- otherwise wait until the commit's `ci / gate` status reads success on the forge (the
  TestFlight gate checks it again), then create the annotated tag `v<version>` on the pushed
  commit and push it over SSH with the repository's release deploy key. A tag that another
  run created meanwhile counts as done.

Why a deploy key: the forge starts no workflow from a push made with the job's own token, so
a tag created through the API with it never started testflight.yml. A push with the deploy
key is an ordinary push and starts it.

Tag times are `creatordate`: the tagger date of an annotated tag, the commit date of a
lightweight one. A tag dated more than five minutes in the future is ignored with a warning,
so a wrong date cannot hold the window shut.

The tag then starts testflight.yml, whose own gate (ci/testflight_gate.py) checks again that
the commit is on `main`, has a successful `ci / gate` status and carries the tag's version.

A run that the two-hour window skipped can be cut later without a new push: the
release-candidate.yml workflow, dispatched on `main`, runs this with `--dispatched` on main's
tip. The same checks apply, with three differences, so a dispatched run that tagged nothing
ends red with its reason: a skip is an error; the gate is read once, not waited for (the
dispatched run holds the one-job short lane that main's own gate needs, so main must already
be green); and a tag that another run created meanwhile counts as done only when it is on
this commit.

Usage: release_candidate.py <commit> [--project project.yml] [--dry-run] [--dispatched]
Tag times come from `git for-each-ref` (the job fetches tags first). Creating the tag needs
GITHUB_SERVER_URL and GITHUB_REPOSITORY (the gate check), and RELEASE_TAG_SSH_URL (ssh://),
RELEASE_TAG_KEY_FILE (the deploy key's private key) and RELEASE_TAG_KNOWN_HOSTS_FILE (the
forge's pinned SSH host key) in the environment.
"""

from __future__ import annotations

import argparse
import os
import re
import shlex
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from testflight_gate import fetch_statuses, gate_status, marketing_versions  # noqa: E402

RELEASE_TAG = re.compile(r"^v\d+\.\d+\.\d+$")
WINDOW_SECONDS = 2 * 60 * 60
CLOCK_SKEW_SECONDS = 5 * 60
GATE_WAIT_SECONDS = 5 * 60
GATE_POLL_SECONDS = 15


def decide(versions: list[str], tags: dict[str, int], now: int, is_tip: bool = True,
           window: int = WINDOW_SECONDS) -> tuple[str, str]:
    """Return ("tag", "vX.Y.Z"), ("skip", reason) or ("error", reason)."""
    if not versions:
        return "error", "project.yml has no MARKETING_VERSION"
    if len(set(versions)) != 1:
        return "error", "project.yml MARKETING_VERSION values differ: " + ", ".join(sorted(set(versions)))
    tag = "v" + versions[0]
    if not RELEASE_TAG.match(tag):
        return "error", f"MARKETING_VERSION {versions[0]} is not X.Y.Z"
    if tag in tags:
        return "skip", f"{tag} already exists: nothing unreleased"
    if not is_tip:
        return "skip", "a newer commit is on main; its run decides the candidate"
    recent = sorted((name for name, created in tags.items()
                     if RELEASE_TAG.match(name) and -CLOCK_SKEW_SECONDS <= now - created < window),
                    key=lambda name: tags[name])
    if recent:
        last = recent[-1]
        wait = window - (now - tags[last])
        return "skip", f"{last} was tagged less than two hours ago; {tag} waits about {wait // 60 + 1} min for the next green push"
    return "tag", tag


def future_tags(tags: dict[str, int], now: int) -> list[str]:
    return sorted(name for name, created in tags.items()
                  if RELEASE_TAG.match(name) and created - now > CLOCK_SKEW_SECONDS)


def local_tags() -> dict[str, int]:
    out = subprocess.run(["git", "for-each-ref", "--format=%(refname:strip=2) %(creatordate:unix)", "refs/tags"],
                         check=True, capture_output=True, text=True).stdout
    tags = {}
    for line in out.splitlines():
        name, _, created = line.rpartition(" ")
        if name and created.isdigit():
            tags[name] = int(created)
    return tags


def main_tip() -> str:
    out = subprocess.run(["git", "ls-remote", f"{os.environ['GITHUB_SERVER_URL']}/{os.environ['GITHUB_REPOSITORY']}.git",
                          "refs/heads/main"], check=True, capture_output=True, text=True).stdout
    return out.split()[0] if out.split() else ""


def remote_has_tag(tag: str) -> bool:
    out = subprocess.run(["git", "ls-remote", "--tags", f"{os.environ['GITHUB_SERVER_URL']}/{os.environ['GITHUB_REPOSITORY']}.git",
                          f"refs/tags/{tag}"], check=True, capture_output=True, text=True).stdout
    return bool(out.strip())


def remote_tag_commit(tag: str) -> str:
    """The commit the remote tag `tag` points at (peeled for an annotated tag), or ""."""
    out = subprocess.run(["git", "ls-remote", "--tags", f"{os.environ['GITHUB_SERVER_URL']}/{os.environ['GITHUB_REPOSITORY']}.git",
                          f"refs/tags/{tag}", f"refs/tags/{tag}^{{}}"], check=True, capture_output=True, text=True).stdout
    refs = dict(reversed(line.split("\t", 1)) for line in out.splitlines() if "\t" in line)
    return refs.get(f"refs/tags/{tag}^{{}}") or refs.get(f"refs/tags/{tag}", "")


def wait_for_gate(server: str, repo: str, commit: str, wait: int = GATE_WAIT_SECONDS,
                  poll: int = GATE_POLL_SECONDS, fetch=fetch_statuses, sleep=time.sleep) -> str | None:
    """None once the commit's `ci / gate` status reads success, else the last reason."""
    reason = "not read"
    attempts = 1 if wait <= 0 else max(1, wait // poll) + 1  # wait 0: one read, no sleep
    for attempt in range(attempts):
        if attempt:
            sleep(poll)
        try:
            reason = gate_status(fetch(server, repo, commit))
        except (OSError, ValueError) as error:
            reason = f"statuses unreadable: {error}"
        if reason is None:
            return None
    return reason


TAGGER = ("-c", "user.name=release-candidate", "-c", "user.email=release-candidate@noreply.invalid")


def push_tag(ssh_url: str, key_file: str, known_hosts_file: str, tag: str, commit: str,
             run=subprocess.run) -> None:
    """Create the annotated tag `tag` on `commit` here and push only that tag to `ssh_url`.

    The SSH command uses only `key_file`, checks the host against `known_hosts_file` and
    never asks; a failure raises CalledProcessError."""
    if not RELEASE_TAG.match(tag) or not re.fullmatch(r"[0-9a-f]{40}", commit):
        raise ValueError(f"refused tag {tag!r} on {commit!r}")
    if not ssh_url.startswith("ssh://"):
        raise ValueError("RELEASE_TAG_SSH_URL is not an ssh:// URL")
    ssh = " ".join(shlex.quote(part) for part in (
        "ssh", "-i", key_file, "-o", "IdentitiesOnly=yes", "-o", "BatchMode=yes",
        "-o", f"UserKnownHostsFile={known_hosts_file}", "-o", "StrictHostKeyChecking=yes"))
    run(["git", *TAGGER, "tag", "-a", tag, "-m", f"Release {tag}", commit], check=True)
    env = dict(os.environ, GIT_SSH_COMMAND=ssh)
    run(["git", "push", ssh_url, f"refs/tags/{tag}:refs/tags/{tag}"], check=True, env=env)


def _has_content(path: str) -> bool:
    """True when `path` is a file holding more than whitespace (the step writes the secret or
    variable into it, so an unset one leaves it empty or one newline)."""
    try:
        return bool(Path(path).read_text().strip())
    except (OSError, UnicodeDecodeError):
        return False


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("commit")
    parser.add_argument("--project", default="project.yml")
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("--dispatched", action="store_true",
                        help="run by hand (release-candidate.yml): a skip is an error")
    args = parser.parse_args(argv)
    if not re.fullmatch(r"[0-9a-f]{40}", args.commit):
        print(f"::error title=release candidate::not a full commit id: {args.commit}")
        return 1
    now = int(time.time())
    tags = local_tags()
    for name in future_tags(tags, now):
        print(f"::warning title=release candidate::{name} is dated in the future; ignored for the two-hour window")
    try:
        is_tip = args.dry_run or main_tip() == args.commit
    except (OSError, subprocess.CalledProcessError, KeyError) as error:
        print(f"::error title=release candidate::could not read the tip of main: {error}")
        return 1
    action, detail = decide(marketing_versions(Path(args.project).read_text()), tags, now, is_tip=is_tip)
    if action == "error":
        print(f"::error title=release candidate::{detail}")
        return 1
    if action == "skip":
        if args.dispatched:
            hint = "; dispatch it again once the window has passed" if "two hours" in detail else ""
            print(f"::error title=release candidate::not tagged: {detail}{hint}")
            return 1
        print(f"::notice title=release candidate::{detail}")
        return 0
    if args.dry_run:
        print(f"::notice title=release candidate::would tag {detail} on {args.commit}")
        return 0
    server = os.environ.get("GITHUB_SERVER_URL", "")
    repo = os.environ.get("GITHUB_REPOSITORY", "")
    ssh_url = os.environ.get("RELEASE_TAG_SSH_URL", "")
    key_file = os.environ.get("RELEASE_TAG_KEY_FILE", "")
    known_hosts = os.environ.get("RELEASE_TAG_KNOWN_HOSTS_FILE", "")
    missing = [name for name, value in (("GITHUB_SERVER_URL", server), ("GITHUB_REPOSITORY", repo),
                                        ("RELEASE_TAG_SSH_URL", ssh_url), ("RELEASE_TAG_KEY_FILE", key_file),
                                        ("RELEASE_TAG_KNOWN_HOSTS_FILE", known_hosts)) if not value]
    if not missing and not _has_content(key_file):
        missing = ["RELEASE_TAG_KEY_FILE (empty: the RELEASE_TAG_KEY secret is not set)"]
    if not missing and not _has_content(known_hosts):
        missing = ["RELEASE_TAG_KNOWN_HOSTS_FILE (empty: the RELEASE_TAG_KNOWN_HOSTS variable is not set)"]
    if missing:
        print("::error title=release candidate::not tagging: missing " + ", ".join(missing))
        return 1
    reason = wait_for_gate(server, repo, args.commit, wait=0 if args.dispatched else GATE_WAIT_SECONDS)
    if reason is not None:
        print(f"::error title=release candidate::not tagging {detail}: {reason}")
        return 1
    try:
        still_tip = main_tip() == args.commit
    except (OSError, subprocess.CalledProcessError, KeyError) as error:
        print(f"::error title=release candidate::could not read the tip of main: {error}")
        return 1
    if not still_tip:
        if args.dispatched:
            print(f"::error title=release candidate::not tagged: a newer commit reached main during the gate check")
            return 1
        print("::notice title=release candidate::a newer commit reached main during the gate wait; its run decides the candidate")
        return 0
    try:
        push_tag(ssh_url, key_file, known_hosts, detail, args.commit)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        try:
            exists = remote_has_tag(detail)
            on = remote_tag_commit(detail) if exists else ""
        except (OSError, subprocess.CalledProcessError):
            exists, on = False, ""
        if exists and (on == args.commit or not args.dispatched):
            print(f"::notice title=release candidate::{detail} was created meanwhile by another run")
            return 0
        if exists:
            print(f"::error title=release candidate::{detail} was created meanwhile on {on or 'an unreadable commit'}, not on {args.commit}")
            return 1
        print(f"::error title=release candidate::could not create {detail}: {error}")
        return 1
    print(f"::notice title=release candidate::tagged {detail} on {args.commit}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
