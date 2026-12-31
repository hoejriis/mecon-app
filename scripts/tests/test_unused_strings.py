"""Every MECON string is used by a source of the app, and every upstream string that names upstream's app has MECON's wording.

The upstream tables are upstream's own and hold texts this app no longer shows, so they are not checked for use.
"""

import glob
import os
import re
import unittest

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..")
TABLES = os.path.join(ROOT, "MC1", "Resources", "Localization")
OVERRIDES = "MeconIdentity"
SOURCES = ("MC1", "MC1Widgets", "MC1Services/Sources", "Shared")
ENTRY = re.compile(r'^\s*"((?:[^"\\]|\\.)*)"\s*=\s*"((?:[^"\\]|\\.)*)"\s*;', re.M)
PLACEHOLDER = re.compile(r"%(?:\d+\$)?(?:@|l*[du])")
# Strings that were unused before this check. Nothing is added here: a string that is no longer used is removed.
KNOWN = {
    "MeconBackend: conversations.unread",
    "MeconBackend: conversations.unread_capped",
    "MeconBackend: endpoint.header",
    "MeconBackend: join.header",
}
# Upstream texts that name upstream's app and that this app does not show: purchases, themes and the old What's New.
NOT_SHOWN = re.compile(r"Support\.|Appearance\.|whatsNew\.spruce\.|Open MeshCore One$")


def read(path):
    with open(path, encoding="utf-8") as f:
        return f.read()


def pretty(name):
    return "".join(p[0].upper() + p[1:] for p in re.split(r"[^\w]|_", name) if p)


def path_of(table, key):
    """The `L10n` path SwiftGen's structured template gives a key: `signed_out` becomes `signedOut`."""
    *parents, name = key.split(".")
    name = pretty(name)
    return ".".join(["L10n", table, *map(pretty, parents), name[0].lower() + name[1:]])


def entries(language, table):
    return dict(ENTRY.findall(read(os.path.join(TABLES, f"{language}.lproj", f"{table}.strings"))))


def tables(language="en"):
    return sorted(os.path.basename(f)[:-len(".strings")] for f in glob.glob(os.path.join(TABLES, f"{language}.lproj", "*.strings")))


def used(source):
    """Every `L10n` path a source names, itself or through a typealias, with the paths above it."""
    def plain(s):
        return re.sub(r"[\s`]", "", s)

    member = r"(?:\s*\.\s*`?\w+`?)+"
    paths = {plain(p) for p in re.findall(r"\bL10n" + member, source)}
    for alias, target in re.findall(r"typealias (\w+) = (L10n[\w.]*)", source):
        paths |= {target + plain(tail) for tail in re.findall(rf"\b{alias}({member})", source)}
    return {".".join(p.split(".")[:n]) for p in paths for n in range(2, p.count(".") + 2)}


def unused(table, names_in_table, sources):
    names = set().union(*map(used, sources))
    return {f"{table}: {key}" for key in names_in_table if path_of(table, key) not in names}


class MeconStrings(unittest.TestCase):
    def test_no_mecon_string_is_unused(self):
        files = [f for d in SOURCES for f in glob.glob(os.path.join(ROOT, d, "**", "*.swift"), recursive=True)
                 if os.sep + "Generated" + os.sep not in f]
        own = [t for t in tables() if t.startswith("Mecon") and t != OVERRIDES]
        # Guards against a scan that finds nothing to read.
        self.assertGreater(sum(len(entries("en", t)) for t in own), 300)
        self.assertGreater(len(files), 500)
        sources = [read(f) for f in files]
        found = set().union(*(unused(t, entries("en", t), sources) for t in own))
        self.assertEqual(sorted(found - KNOWN), [], "unused: remove them from the table")
        self.assertEqual(sorted(KNOWN - found), [], "used again or gone: take them out of KNOWN")

    def test_every_mecon_table_is_generated(self):
        for file, prefix in (("swiftgen.yml", "- "), ("project.yml", "- $(PROJECT_DIR)/")):
            text = read(os.path.join(ROOT, file))
            for table in tables():
                line = f"{prefix}MC1/Resources/Localization/en.lproj/{table}.strings\n"
                self.assertEqual(line in text, table != OVERRIDES, f"{file}: {table}")

    def test_a_use_is_seen_in_each_form(self):
        keys = ["title", "row.count", "row.signed_out", "footer.disabled"]
        for source, sees in (
            ("Text(L10n.MeconBackend.title)", {"title"}),
            ("L10n.MeconBackend\n  .Row\n  .count(2)", {"row.count"}),
            ("typealias Strings = L10n.MeconBackend.Row\nText(Strings.signedOut)", {"row.signed_out"}),
            ("L10n.MeconBackend.Footer.self", set()),
        ):
            with self.subTest(source=source):
                self.assertEqual(unused("MeconBackend", keys, [source]), {f"MeconBackend: {k}" for k in keys if k not in sees})


class Overrides(unittest.TestCase):
    """`MeconIdentity.strings`: MECON's wording of an upstream string, under `<table>.<key>`."""

    def test_every_language_has_the_same_overrides_of_strings_that_exist(self):
        wanted = set(entries("en", OVERRIDES))
        for language in LANGUAGES:
            own = entries(language, OVERRIDES)
            self.assertEqual(set(own), wanted, language)
            for name, text in own.items():
                if name == "intent.openApp.title":  # MECON's own, read by the system
                    continue
                table, key = name.split(".", 1)
                upstream = entries(language, table)
                self.assertIn(key, upstream, f"{language}: overrides nothing")
                self.assertEqual(PLACEHOLDER.findall(text), PLACEHOLDER.findall(upstream[key]), f"{language}: {name}")

    def test_no_shown_string_names_the_upstream_app(self):
        for language in LANGUAGES:
            own = entries(language, OVERRIDES)
            for table in tables(language):
                for key, text in entries(language, table).items():
                    if "MeshCore One" in text and not NOT_SHOWN.match(key):
                        self.assertIn(f"{table}.{key}", own, f"{language}: add MECON's wording to {OVERRIDES}.strings")


LANGUAGES = sorted(d[:-len(".lproj")] for d in os.listdir(TABLES) if d.endswith(".lproj"))


if __name__ == "__main__":
    unittest.main()
