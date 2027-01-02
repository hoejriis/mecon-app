"""Every string of the app is used by a source of the app: through its `L10n` name, or by its key as a literal."""

import glob
import os
import re
import unittest

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..")
L10N = "MC1/Resources/Generated/L10n.swift"
SOURCES = ("MC1", "MC1Widgets", "MC1Services/Sources")
# Keys the sources build at run time (`RegionalAreas.swift`).
BUILT = ("region.subdivision.",)
# App Intents' parameter summaries: the system looks them up under the text of `Summary("…")`.
SUMMARIES = {"Send ${message} to ${target}", "Send a ${reach} advert"}


def keys(text):
    """`L10n` path -> (table, key), from the generated file."""
    enums, name, found = [], None, {}
    for line in text.splitlines():
        if m := re.match(r"( *)public enum `?(\w+)", line):
            enums = enums[:len(m[1]) // 2] + [m[2]]
        elif m := re.match(r"( *)public static (?:let|func) `?(\w+)", line):
            name = ".".join(enums[:len(m[1]) // 2] + [m[2]])
        if m := re.search(r'L10n\.tr\("(\w+)", "((?:[^"\\]|\\.)*)"', line):
            found[name] = (m[1], m[2])
    return found


def used(source):
    """Every `L10n` path a source names, itself or through a typealias or a variable that holds the enum
    (`let strings = L10n.Settings.Row.self`), with the paths above it."""
    def plain(s):
        return re.sub(r"[\s`]", "", s)

    member = r"(?:\s*\.\s*`?\w+`?)+"
    paths = {plain(p) for p in re.findall(r"\bL10n" + member, source)}
    aliases = re.findall(r"typealias (\w+) = (L10n[\w.]*)", source)
    aliases += re.findall(r"(?:let|var) (\w+) = (L10n[\w.]*)\.self\b", source)
    for alias, target in aliases:
        paths |= {target + plain(tail) for tail in re.findall(rf"\b{alias}({member})", source)}
    return {".".join(p.split(".")[:n]) for p in paths for n in range(2, p.count(".") + 2)}


def unused(l10n, sources):
    names, literals = set(), set()
    for source in sources:
        names |= used(source)
        literals |= set(re.findall(r'"((?:[^"\\\n]|\\.)*)"', source))
    return {f"{table}: {key}" for name, (table, key) in keys(l10n).items()
            if name not in names and key not in literals | SUMMARIES and not key.startswith(BUILT)}


def read(path):
    with open(path, encoding="utf-8") as f:
        return f.read()


class UnusedStrings(unittest.TestCase):
    def test_no_string_of_the_app_is_unused(self):
        l10n = read(os.path.join(ROOT, L10N))
        files = [f for d in SOURCES for f in glob.glob(os.path.join(ROOT, d, "**", "*.swift"), recursive=True)
                 if os.sep + "Generated" + os.sep not in f]
        # Guards against a scan that finds nothing to read.
        self.assertGreater(len(keys(l10n)), 3000)
        self.assertGreater(len(files), 500)
        found = unused(l10n, map(read, files))
        self.assertEqual(sorted(found), [], "unused: remove them from the .strings file of every language and run swiftgen")

    def test_a_use_is_seen_in_each_form(self):
        l10n = """
public enum L10n {
  public enum Settings {
    public static let title = L10n.tr("Settings", "title", fallback: "Title")
    public enum Row {
      public static func count(_ p1: Int) -> String {
        return L10n.tr("Settings", "row.count", p1, fallback: "%d")
      }
      public static let `default` = L10n.tr("Settings", "row.default", fallback: "Default")
    }
    public enum Footer {
      public static let disabled = L10n.tr("Settings", "footer.disabled", fallback: "Off")
    }
  }
}
"""
        every = {"Settings: title", "Settings: row.count", "Settings: row.default", "Settings: footer.disabled"}
        for source, sees in (
            ("Text(L10n.Settings.title)", {"Settings: title"}),
            ("L10n.Settings\n  .Row\n  .count(2)", {"Settings: row.count"}),
            ("typealias Strings = L10n.Settings.Row\nText(Strings.default)", {"Settings: row.default"}),
            ("let strings = L10n.Settings.Row.self\nText(strings.count(2))", {"Settings: row.count"}),
            ('LocalizedStringResource("footer.disabled", table: "Settings")', {"Settings: footer.disabled"}),
            ("L10n.Settings.Footer.self", set()),
        ):
            with self.subTest(source=source):
                self.assertEqual(unused(l10n, [source]), every - sees)


if __name__ == "__main__":
    unittest.main()
