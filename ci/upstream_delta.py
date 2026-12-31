#!/usr/bin/env python3
"""Check docs/upstream-delta.tsv against the difference from the pinned upstream commit.

The register lists every upstream path that is modified, deleted or renamed, with the keys of
the rows in the local-changes table of docs/UPSTREAM.md that explain it. The pin is read from
the "Pinned revision" table of the same page.

Usage: upstream_delta.py [REV]        check REV (default HEAD); exit 1 on any difference
       upstream_delta.py --print-pin  print the pinned upstream commit

In CI the counts also go to the run summary.
"""

import argparse
import os
import re
import subprocess
import sys

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
DOC = os.path.join("docs", "UPSTREAM.md")
REGISTER = os.path.join("docs", "upstream-delta.tsv")
HEADER = "path\tstatus\tchange"


class Problem(Exception):
    """The doc, the register or git's output cannot be read."""


def section(doc, title):
    """The text under the `## title` heading, up to the next heading of that level."""
    match = re.search(rf"^## {re.escape(title)}\n(.*?)(?=^## |\Z)", doc, re.MULTILINE | re.DOTALL)
    if not match:
        raise Problem(f"{DOC} has no '## {title}' section")
    return match.group(1)


def read_pin(doc):
    match = re.search(r"^\| Commit \| `([0-9a-f]{40})` \|", section(doc, "Pinned revision"), re.MULTILINE)
    if not match:
        raise Problem(f"{DOC} has no '| Commit | `<40 hex digits>` |' row under 'Pinned revision'")
    return match.group(1)


def read_keys(doc):
    """Keys of the local-changes table: the backticked first column of each row."""
    table = section(doc, "Local changes to upstream files")
    return set(re.findall(r"^\| `([a-z0-9-]+)` \|", table, re.MULTILINE))


def parse_name_status(text):
    """`git diff --name-status -M` output as ({upstream path: M|D|R}, number of added paths)."""
    changed, added = {}, 0
    for line in text.splitlines():
        if not line:
            continue
        fields = line.split("\t")
        status = fields[0][:1]
        if status == "A" and len(fields) == 2:
            added += 1
        elif status in ("M", "T", "D") and len(fields) == 2:
            changed[fields[1]] = "D" if status == "D" else "M"
        elif status == "R" and len(fields) == 3:
            changed[fields[1]] = "R"
        else:
            raise Problem(f"unexpected git diff line: {line!r}")
    return changed, added


def parse_register(text):
    """The register as ({path: (status, [keys])}, [errors])."""
    lines = text.splitlines()
    if not lines or lines[0] != HEADER:
        raise Problem(f"{REGISTER} must start with the header line 'path<TAB>status<TAB>change'")
    entries, errors, previous = {}, [], ""
    for number, line in enumerate(lines[1:], 2):
        fields = line.split("\t")
        if len(fields) != 3 or not all(fields):
            errors.append(f"line {number}: expected path<TAB>status<TAB>change: {line!r}")
            continue
        path, status, change = fields
        if path in entries:
            errors.append(f"line {number}: listed twice: {path}")
        elif path < previous:
            # Checked here, not only by the unit test: CI skips that test on a docs-only change.
            errors.append(f"line {number}: out of order (the register is sorted by path): {path}")
        previous = max(previous, path)
        entries[path] = (status, change.split(","))
    return entries, errors


def check(name_status, register, doc):
    """Compare the three texts. Returns (counts, problems); no problems means they agree."""
    changed, added = parse_name_status(name_status)
    entries, problems = parse_register(register)
    keys = read_keys(doc)
    for path in sorted(changed.keys() - entries.keys()):
        problems.append(f"differs from upstream but is not registered: {changed[path]} {path}")
    for path in sorted(entries.keys() - changed.keys()):
        problems.append(f"registered but no longer differs from upstream: {path}")
    for path in sorted(entries):
        status, change = entries[path]
        if path in changed and status != changed[path]:
            problems.append(f"status is {changed[path]}, registered as {status}: {path}")
        for key in change:
            if key not in keys:
                problems.append(f"unknown change key '{key}': {path}")
    problems += [f"an upstream string table is edited, use a Mecon*.strings table: {path}"
                 for path in sorted(changed) if path.endswith((".strings", ".stringsdict"))]
    statuses = list(changed.values())
    counts = {
        "modified": statuses.count("M"),
        "deleted": statuses.count("D"),
        "renamed": statuses.count("R"),
        "added": added,
        "registered": len(entries),
    }
    return counts, problems


def git_name_status(pin, rev):
    command = ["git", "-c", "core.quotePath=false", "diff", "--name-status", "-M", pin, rev, "--"]
    result = subprocess.run(command, cwd=ROOT, capture_output=True, text=True)
    if result.returncode != 0:
        raise Problem(f"git diff failed (is the pinned commit fetched?): {result.stderr.strip()}")
    return result.stdout


def summarize(counts, problems):
    """Append the counts to the run summary, when there is one."""
    path = os.environ.get("GITHUB_STEP_SUMMARY")
    if not path:
        return
    with open(path, "a", encoding="utf-8") as f:
        f.write("### Difference from upstream\n\n| Paths | Count |\n|---|---|\n")
        f.writelines(f"| {name} | {count} |\n" for name, count in counts.items())
        f.write(f"| problems | {len(problems)} |\n")


def read(path):
    with open(os.path.join(ROOT, path), encoding="utf-8") as f:
        return f.read()


def main(argv=None, name_status=git_name_status, read_file=read):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("rev", nargs="?", default="HEAD")
    parser.add_argument("--print-pin", action="store_true")
    args = parser.parse_args(argv)
    try:
        doc = read_file(DOC)
        pin = read_pin(doc)
        if args.print_pin:
            print(pin)
            return 0
        counts, problems = check(name_status(pin, args.rev), read_file(REGISTER), doc)
    except (Problem, OSError) as error:
        print(f"upstream delta: {error}", file=sys.stderr)
        return 1
    for problem in problems:
        print(problem)
    print("upstream delta: " + ", ".join(f"{name} {count}" for name, count in counts.items()))
    summarize(counts, problems)
    if problems:
        print(f"upstream delta: {len(problems)} problem(s); update {REGISTER} (see {DOC})")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
