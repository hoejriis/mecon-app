#!/usr/bin/env python3
"""Write the sitting sheet: every owner step on the open Awaiting UAT Issues, for the current build.

An owner step is an Issue comment whose first non-empty line is `**Owner step**`, written by the
repository's owner or a collaborator; the latest one on each Issue counts. Anyone else's comment is
ignored, so a public commenter cannot put text on the sheet. CONTRIBUTING.md describes the format.
The sheet comment the script edits is only ever one written by the account of its own token.

    python3 scripts/sitting_sheet.py --dry-run
    FORGE_TOKEN=... python3 scripts/sitting_sheet.py --post --issue 14
"""

import argparse
import json
import os
import re
import sys
import urllib.error
import urllib.parse
import urllib.request

LABEL = "Awaiting UAT"
STEP_MARKER = "**Owner step**"
SHEET_MARKER = "<!-- sitting-sheet -->"
CURRENT_BUILD = "the current TestFlight build"
# In the order one pass takes them.
GROUPS = (
    ("first", "First, before the other steps"),
    ("none", "No radio needed"),
    ("radio", "Radio over BLE"),
    ("device", "Paired Companion or physical device"),
)
DEFAULT_GROUP = "device"
PAGE_SIZE = 50


class Forge:
    """The few calls the sheet needs, on one repository."""

    def __init__(self, api, repo, token=None, opener=urllib.request.urlopen):
        self.api = api.rstrip("/")
        self.base = f"{self.api}/repos/{repo}"
        self.owner = repo.split("/", 1)[0]
        self.token = token
        self.opener = opener
        self.known = {}

    def maintains(self, login):
        """Whether `login` is the repository's owner or one of its collaborators."""
        if not login:
            return False
        if login.lower() == self.owner.lower():
            return True
        if login not in self.known:
            try:
                self.request("GET", f"/collaborators/{urllib.parse.quote(login)}")
                self.known[login] = True
            except urllib.error.HTTPError as error:
                if error.code not in (404, 422):  # 422: no such user (a deleted account)
                    raise ValueError(f"cannot tell whether {login} is a collaborator (HTTP {error.code}); "
                                     "the check needs FORGE_TOKEN") from error
                self.known[login] = False
        return self.known[login]

    def whoami(self):
        return json.loads(self.request("GET", "/user", root=True))["login"]

    def request(self, method, path, data=None, root=False):
        headers = {"Accept": "application/json", "User-Agent": "sitting-sheet"}
        if self.token:
            headers["Authorization"] = f"token {self.token}"
        body = None
        if data is not None:
            headers["Content-Type"] = "application/json"
            body = json.dumps(data).encode()
        request = urllib.request.Request((self.api if root else self.base) + path, data=body, headers=headers, method=method)
        with self.opener(request, timeout=30) as response:
            return response.read().decode()

    def pages(self, path, **query):
        """Every item of a list endpoint. Stops at an empty page, or at one with nothing new:
        the forge's comment list ignores `page` and returns everything each time."""
        items, seen, page = [], set(), 1
        while True:
            params = urllib.parse.urlencode({**query, "page": page, "limit": PAGE_SIZE})
            batch = json.loads(self.request("GET", f"{path}?{params}"))
            new = []
            for item in batch:
                # A tag's id is its commit, which two tags can share; its name is unique.
                key = item.get("name") if path == "/tags" else item.get("id")
                if key not in seen:
                    seen.add(key)
                    new.append(item)
            if not new:
                return items
            items += new
            page += 1


def first_line(body):
    return next((line.strip() for line in (body or "").splitlines() if line.strip()), "")


def author(comment):
    return (comment.get("user") or {}).get("login") or ""


def latest_step(comments, trusted=lambda login: True):
    marked = [c for c in comments if first_line(c.get("body")) == STEP_MARKER and trusted(author(c))]
    return max(marked, key=lambda c: c["id"]) if marked else None


def parse_step(body):
    """(group, text) of a step comment, without its marker and `Needs:` lines."""
    lines = body.strip().splitlines()[1:]
    group, text = DEFAULT_GROUP, []
    found = False
    for line in lines:
        needs = re.fullmatch(r"\s*Needs:\s*(\S+)\s*", line)
        if needs and not found:
            found = True
            value = needs.group(1).lower()
            if value in dict(GROUPS):
                group = value
            continue
        text.append(line)
    return group, "\n".join(text).strip()


def version_key(name):
    match = re.fullmatch(r"v?(\d+)\.(\d+)\.(\d+)", name)
    return tuple(int(part) for part in match.groups()) if match else None


def newest_tag(tags, ceiling):
    """The highest `vX.Y.Z` tag not above `ceiling`, the app's own version. The repository also
    carries upstream's tags, whose numbers are higher and are not builds of this app."""
    ours = [t for t in tags if t["name"].startswith("v") and version_key(t["name"])
            and version_key(t["name"]) <= ceiling]
    return max(ours, key=lambda t: version_key(t["name"])) if ours else None


def marketing_version(forge):
    text = forge.request("GET", "/raw/project.yml")
    found = [version_key(v) for v in re.findall(r"MARKETING_VERSION:\s*[\"']?([\d.]+)", text)]
    found = [v for v in found if v]
    if not found:
        raise ValueError("project.yml names no MARKETING_VERSION")
    return max(found)


def build_name(forge, build=None):
    """`TestFlight X.Y.Z (build N)`: N is `build` (the TestFlight run's number) when given, else one
    a tag or release message names; without either, just the version."""
    tag = newest_tag(forge.pages("/tags"), marketing_version(forge))
    if tag is None:
        return CURRENT_BUILD
    version = tag["name"][1:]
    if build:
        return f"TestFlight {version} (build {build})"
    messages = [tag.get("message") or ""]
    messages += [f"{r.get('name') or ''}\n{r.get('body') or ''}"
                 for r in forge.pages("/releases") if r.get("tag_name") == tag["name"]]
    for message in messages:
        number = re.search(rf"\bbuild\s+(\d+)\b|{re.escape(version)}\s+\((\d+)\)", message, re.IGNORECASE)
        if number:
            return f"TestFlight {version} (build {number.group(1) or number.group(2)})"
    return f"TestFlight {version}"


def plain(text):
    """An Issue title as inert text: no HTML comment, tag, link, image or mention can start in it."""
    for char, entity in (("&", "&amp;"), ("<", "&lt;"), (">", "&gt;"), ("[", "&#91;"), ("]", "&#93;"),
                         ("!", "&#33;"), ("@", "&#64;"), ("`", "&#96;"), ("*", "&#42;"), ("_", "&#95;")):
        text = text.replace(char, entity)
    return " ".join(text.split())


def render(build, entries, processing=None):
    """`entries` are (issue, step comment or None); `processing` is testflight_status.py's result line."""
    steps = {group: [] for group, _ in GROUPS}
    missing = []
    for issue, comment in sorted(entries, key=lambda e: e[0]["number"]):
        if comment is None:
            missing.append(issue)
            continue
        group, text = parse_step(comment["body"])
        text = re.sub(re.escape(CURRENT_BUILD), lambda _: build, text, flags=re.IGNORECASE)
        steps[group].append((issue, comment, text))
    out = [SHEET_MARKER, f"## Sitting sheet: {build}", "",
           f"{len(entries)} open {LABEL} Issues; {len(entries) - len(missing)} with an owner step."]
    if processing:
        out += ["", plain(processing)]
    for group, title in GROUPS:
        if not steps[group]:
            continue
        out += ["", f"## {title}"]
        for issue, comment, text in steps[group]:
            link = f" ([step]({comment['html_url']}))" if comment.get("html_url") else ""
            out += ["", f"### Issue #{issue['number']}: {plain(issue['title'])}{link}", "", text]
    if missing:
        out += ["", "## No current owner step", ""]
        out += [f"- Issue #{issue['number']}: {plain(issue['title'])}" for issue in missing]
    return "\n".join(out) + "\n"


def sheet(forge, build=None, processing=None):
    issues = forge.pages("/issues", state="open", type="issues", labels=LABEL)
    entries = [(i, latest_step(forge.pages(f"/issues/{i['number']}/comments"), forge.maintains)) for i in issues]
    return render(build_name(forge, build), entries, processing)


def post(forge, issue, body):
    """Edit this account's sheet comment on `issue`, or write it when there is none."""
    me = forge.whoami()
    existing = [c for c in forge.pages(f"/issues/{issue}/comments")
                if (c.get("body") or "").split("\n", 1)[0].strip() == SHEET_MARKER and author(c) == me]
    if existing:
        comment = min(existing, key=lambda c: c["id"])
        forge.request("PATCH", f"/issues/comments/{comment['id']}", {"body": body})
        return f"edited comment {comment['id']} on Issue #{issue}"
    forge.request("POST", f"/issues/{issue}/comments", {"body": body})
    return f"added the sheet comment on Issue #{issue}"


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    parser.add_argument("--api", default="https://git.deimos.dk/api/v1", help="forge API base")
    parser.add_argument("--repo", default=os.environ.get("GITHUB_REPOSITORY", "hoejriis/mecon-app"))
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--dry-run", action="store_true", help="print the sheet")
    mode.add_argument("--post", action="store_true", help="write it on the Issue given by --issue")
    parser.add_argument("--issue", type=int)
    parser.add_argument("--build", type=int, help="the TestFlight build number (testflight.yml's run number)")
    parser.add_argument("--processing", help="App Store Connect's processing result line for that build")
    args = parser.parse_args(argv)
    if args.post and args.issue is None:
        parser.error("--post needs --issue")
    forge = Forge(args.api, args.repo, os.environ.get("FORGE_TOKEN"))
    body = sheet(forge, args.build, args.processing)
    if args.dry_run:
        sys.stdout.write(body)
    else:
        print(post(forge, args.issue, body))
    return 0


if __name__ == "__main__":
    sys.exit(main())
