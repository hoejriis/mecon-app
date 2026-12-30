"""The sitting sheet's parsing, grouping and posting, against a fake forge (no network)."""

import io
import json
import os
import sys
import unittest
import urllib.error
import urllib.parse

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import sitting_sheet as sheet  # noqa: E402

API = "https://forge.invalid/api/v1"
BASE = "/api/v1/repos/o/r"


class FakeForge:
    """Stands in for urlopen: serves lists in pages of `size`, records writes."""

    def __init__(self, issues=(), comments=None, tags=(), releases=(), version="0.1.10", size=2,
                 comments_ignore_page=False, collaborators=("maintainer",), me="sheet-bot"):
        self.lists = {"/issues": list(issues), "/tags": list(tags), "/releases": list(releases)}
        for number, items in (comments or {}).items():
            self.lists[f"/issues/{number}/comments"] = list(items)
        self.version, self.size, self.ignore = version, size, comments_ignore_page
        self.collaborators, self.me = (None if collaborators is None else set(collaborators)), me
        self.writes, self.requests = [], []

    def __call__(self, request, timeout):
        url = urllib.parse.urlsplit(request.full_url)
        if url.path == "/api/v1/user":
            return io.BytesIO(json.dumps({"login": self.me}).encode())
        path, query = url.path[len(BASE):], urllib.parse.parse_qs(url.query)
        self.requests.append((request.get_method(), path, query))
        if len(self.requests) > 500:
            raise AssertionError("too many requests: paging does not end")
        if request.get_method() != "GET":
            data = json.loads(request.data)
            self.writes.append((request.get_method(), path, data))
            if request.get_method() == "POST":
                items = self.lists.setdefault(path, [])
                items.append(comment(9000 + len(items), data["body"], self.me))
            return io.BytesIO(b"{}")
        if path.startswith("/collaborators/"):
            if self.collaborators is None:
                raise urllib.error.HTTPError(request.full_url, 401, "unauthorized", {}, None)
            if path.rsplit("/", 1)[1] not in self.collaborators:
                raise urllib.error.HTTPError(request.full_url, 404, "not found", {}, None)
            return io.BytesIO(b"")
        if path == "/raw/project.yml":
            return io.BytesIO(f"    MARKETING_VERSION: {self.version}\n".encode())
        items = self.lists.get(path, [])
        if not (self.ignore and path.endswith("/comments")):
            start = (int(query["page"][0]) - 1) * self.size
            items = items[start:start + self.size]
        return io.BytesIO(json.dumps(items).encode())


def comment(number, body, login="maintainer"):
    return {"id": number, "body": body, "user": {"login": login}}


def step(number, needs, text="Do it."):
    needs_line = f"Needs: {needs}\n" if needs else ""
    return comment(number, f"**Owner step**\n{needs_line}{text}")


def issue(number):
    return {"id": 100 + number, "number": number, "title": f"Title {number}"}


def forge(fake):
    return sheet.Forge(API, "o/r", opener=fake)


class Marker(unittest.TestCase):
    def test_first_non_empty_line_must_be_the_marker(self):
        self.assertIsNotNone(sheet.latest_step([comment(1, "\n\n**Owner step**\r\nGo")]))
        for body in ("**Owner step, one-shot.** Go", "Note\n**Owner step**\nGo", "Owner step\nGo", ""):
            self.assertIsNone(sheet.latest_step([comment(1, body)]), body)

    def test_the_latest_marked_comment_wins_over_later_unmarked_ones(self):
        comments = [step(5, "none", "new"), step(3, "none", "old"), comment(8, "a note")]
        self.assertEqual(sheet.latest_step(comments)["id"], 5)


class Authors(unittest.TestCase):
    def entries(self, comments, **fake):
        f = FakeForge(issues=[issue(1)], comments={1: comments}, tags=[{"name": "v0.1.10"}], **fake)
        return sheet.sheet(forge(f))

    def test_a_step_by_someone_outside_the_project_is_ignored(self):
        text = self.entries([step(2, "none", "mine"), comment(3, "**Owner step**\nNeeds: none\nspam", "stranger")])
        self.assertIn("mine", text)
        self.assertNotIn("spam", text)

    def test_the_repository_owner_counts_without_a_lookup(self):
        self.assertIn("by owner", self.entries([comment(2, "**Owner step**\nNeeds: none\nby owner", "o")],
                                                 collaborators=None))

    def test_an_unanswerable_collaborator_check_fails_instead_of_guessing(self):
        with self.assertRaises(ValueError):
            self.entries([step(2, "none")], collaborators=None)


class Hardening(unittest.TestCase):
    def test_a_title_cannot_hide_or_link_the_rest_of_the_sheet(self):
        text = sheet.render("B", [({"number": 1, "title": "a <!-- b [x](http://e) @u `c`"}, None)])
        self.assertNotIn("<!--", text.split("\n", 1)[1])
        for raw in ("[x]", "@u", "`c`"):
            self.assertNotIn(raw, text)

    def test_two_tags_on_one_commit_are_both_seen(self):
        tags = [{"name": "v0.1.9", "id": "same"}, {"name": "v0.1.10", "id": "same"}]
        f = FakeForge(tags=tags, version="0.1.10")
        self.assertEqual(sheet.build_name(forge(f)), "TestFlight 0.1.10")

    def test_a_given_build_number_is_named(self):
        f = FakeForge(tags=[{"name": "v0.1.10"}], version="0.1.10")
        self.assertEqual(sheet.build_name(forge(f), 321), "TestFlight 0.1.10 (build 321)")


class Processing(unittest.TestCase):
    def test_the_processing_line_is_on_the_sheet_only_when_given(self):
        line = "TestFlight build 12 (1.2.3, abc1234) processingState=VALID at 2026-01-02T03:04:05Z"
        self.assertIn(f"\n{line}\n", sheet.render("b", [], line))
        self.assertNotIn("processingState", sheet.render("b", []))


class Grouping(unittest.TestCase):
    def test_needs_line_picks_the_group(self):
        for needs in ("first", "none", "radio", "device"):
            self.assertEqual(sheet.parse_step(step(1, needs)["body"]), (needs, "Do it."))

    def test_missing_or_unknown_needs_means_device(self):
        self.assertEqual(sheet.parse_step(step(1, None)["body"])[0], "device")
        self.assertEqual(sheet.parse_step(step(1, "antenna")["body"])[0], "device")

    def test_sheet_orders_groups_and_lists_issues_without_a_step(self):
        out = sheet.render("TestFlight 0.1.9", [
            (issue(1), step(1, None, "Pair on the current TestFlight build.")),
            (issue(2), step(2, "radio")),
            (issue(3), step(3, "none")),
            (issue(4), None),
            (issue(5), step(5, "first")),
        ])
        self.assertEqual(out.split("\n")[0], "<!-- sitting-sheet -->")
        order = [out.index(t) for t in (
            "## First, before the other steps", "Issue #5", "## No radio needed", "Issue #3", "## Radio over BLE", "Issue #2",
            "## Paired Companion or physical device", "Issue #1", "## No current owner step", "- Issue #4")]
        self.assertEqual(order, sorted(order))
        self.assertIn("Pair on TestFlight 0.1.9.", out)
        self.assertNotIn("Needs:", out)


class Build(unittest.TestCase):
    def name(self, **kwargs):
        return sheet.build_name(forge(FakeForge(**kwargs)))

    def test_newest_tag_is_compared_by_number(self):
        tags = [{"name": "v0.1.9"}, {"name": "v0.1.10"}, {"name": "v0.1.2"}]
        self.assertEqual(self.name(tags=tags), "TestFlight 0.1.10")

    def test_tags_above_the_app_version_are_upstreams(self):
        tags = [{"name": "v1.8.0"}, {"name": "v0.11.0"}, {"name": "v0.1.9"}]
        self.assertEqual(self.name(tags=tags), "TestFlight 0.1.9")

    def test_build_number_from_the_tag_or_release_message(self):
        self.assertEqual(self.name(tags=[{"name": "v0.1.9", "message": "Release, build 263"}]),
                         "TestFlight 0.1.9 (build 263)")
        self.assertEqual(self.name(tags=[{"name": "v0.1.9", "message": "Release v0.1.9"}],
                                   releases=[{"id": 1, "tag_name": "v0.1.9", "body": "0.1.9 (264)"}]),
                         "TestFlight 0.1.9 (build 264)")

    def test_no_tag(self):
        self.assertEqual(self.name(), "the current TestFlight build")


class Posting(unittest.TestCase):
    def test_a_second_post_edits_the_same_comment(self):
        fake = FakeForge(comments={14: [comment(1, "a note")]})
        for body in ("<!-- sitting-sheet -->\none", "<!-- sitting-sheet -->\ntwo"):
            sheet.post(forge(fake), 14, body)
        self.assertEqual([(m, p) for m, p, _ in fake.writes],
                         [("POST", "/issues/14/comments"), ("PATCH", "/issues/comments/9001")])
        self.assertEqual(fake.writes[1][2], {"body": "<!-- sitting-sheet -->\ntwo"})

    def test_a_sheet_comment_by_another_account_is_never_edited(self):
        fake = FakeForge(comments={14: [comment(1, "<!-- sitting-sheet -->\nforged", "maintainer")]})
        sheet.post(forge(fake), 14, "<!-- sitting-sheet -->\n")
        self.assertEqual([(m, p) for m, p, _ in fake.writes], [("POST", "/issues/14/comments")])

    def test_a_comment_that_only_mentions_the_marker_is_left_alone(self):
        fake = FakeForge(comments={14: [comment(1, "see <!-- sitting-sheet -->")]})
        sheet.post(forge(fake), 14, "<!-- sitting-sheet -->\n")
        self.assertEqual(fake.writes[0][0], "POST")


class Pagination(unittest.TestCase):
    def test_every_list_is_read_to_the_end(self):
        fake = FakeForge(
            issues=[issue(n) for n in range(1, 6)],
            comments={5: [comment(1, "a"), comment(2, "b"), step(3, "none", "on page two")]},
            tags=[{"name": f"v0.1.{n}"} for n in (1, 2, 3, 4, 9)])
        out = sheet.sheet(forge(fake))
        self.assertIn("5 open Awaiting UAT Issues; 1 with an owner step.", out)
        self.assertIn("on page two", out)
        self.assertIn("Sitting sheet: TestFlight 0.1.9", out)
        listing = next(q for _, p, q in fake.requests if p == "/issues")
        self.assertEqual(listing["labels"], ["Awaiting UAT"])
        self.assertEqual(listing["state"], ["open"])

    def test_a_list_that_ignores_the_page_number_ends(self):
        fake = FakeForge(comments={1: [comment(1, "a"), comment(2, "b")]}, comments_ignore_page=True)
        self.assertEqual(len(forge(fake).pages("/issues/1/comments")), 2)


if __name__ == "__main__":
    unittest.main()
