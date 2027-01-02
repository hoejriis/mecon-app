"""Every Swift package the app resolves has a notice in the Settings bundle (`MC1/Settings.bundle/Packages`)."""

import glob
import json
import os
import plistlib
import re
import unittest

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..")
BUNDLE = os.path.join(ROOT, "MC1", "Settings.bundle")
# Package identity -> (notice file, words of that package's own notice). A new package needs a row and a notice.
NOTICES = {
    "emojibase-bindings": ("Emojibase", "Apache License"),
    "maplibre-gl-native-distribution": ("MapLibre", "MapLibre contributors"),
    "meshcore": ("MeshCore", "The MIT License (MIT)"),
    "swift-asn1": ("SwiftASN1", "The SwiftASN1 Project"),
    "swift-crypto": ("SwiftCrypto", "The SwiftCrypto Project"),
    "swift-docc-plugin": ("SwiftDocCPlugin", "Apache License"),
    "swift-docc-symbolkit": ("SymbolKit", "Apache License"),
    "swift-http-types": ("SwiftHTTPTypes", "The Swift HTTP Types Project"),
    "swift-openapi-runtime": ("SwiftOpenAPIRuntime", "The SwiftOpenAPIGenerator Project"),
    "swiftui-messaging-ui": ("MessagingUI", "Apache License"),
}
# This project's own packages (the root LICENSE), and the code generator's lock file: a build tool, not in the app.
OWN = {"mc1services", "meconreaderapi"}
NOT_SHIPPED = "MECONReaderClient/Generator/Package.resolved"


def identity(url):
    return url.rstrip("/").rsplit("/", 1)[-1].removesuffix(".git").lower()


def project_packages():
    """The packages `project.yml` names: a remote one by its URL, a local one by its path."""
    with open(os.path.join(ROOT, "project.yml"), encoding="utf-8") as handle:
        block = re.search(r"^packages:\n((?:  .*\n)+)", handle.read(), re.M)[1]
    return {identity(value) for value in re.findall(r"^    (?:url|path): (\S+)", block, re.M)}


def resolved_packages():
    found = {}
    for path in glob.glob(os.path.join(ROOT, "*", "**", "Package.resolved"), recursive=True):
        name = os.path.relpath(path, ROOT)
        if name == NOT_SHIPPED or "/.build/" in name or "/checkouts/" in name:
            continue
        with open(path, encoding="utf-8") as handle:
            found[name] = {pin["identity"] for pin in json.load(handle)["pins"]}
    return found


def listed_files():
    with open(os.path.join(BUNDLE, "Acknowledgements.plist"), "rb") as handle:
        rows = plistlib.load(handle)["PreferenceSpecifiers"]
    return [row["File"].removeprefix("Packages/") for row in rows if "File" in row]


class PackageNotices(unittest.TestCase):
    def test_every_resolved_package_has_a_row(self):
        resolved = resolved_packages()
        self.assertEqual(
            sorted(resolved),
            [f"{name}/Package.resolved" for name in ("MC1Services", "MECONReaderAPI", "MECONReaderClient", "MeshCore")],
        )
        packages = set().union(project_packages() - OWN, *resolved.values())
        self.assertEqual(packages, set(NOTICES))

    def test_every_notice_is_the_package_s_own_and_is_listed(self):
        listed = listed_files()
        for package, (name, words) in NOTICES.items():
            with self.subTest(package=package):
                self.assertIn(name, listed)
                with open(os.path.join(BUNDLE, "Packages", f"{name}.plist"), "rb") as handle:
                    text = "".join(row.get("FooterText", "") for row in plistlib.load(handle)["PreferenceSpecifiers"])
                self.assertIn(words, text)

    def test_the_list_and_the_files_agree(self):
        files = [os.path.basename(path).removesuffix(".plist") for path in glob.glob(os.path.join(BUNDLE, "Packages", "*.plist"))]
        self.assertEqual(sorted(listed_files()), sorted(files))

    def test_the_meshcore_notice_is_its_license_file(self):
        with open(os.path.join(BUNDLE, "Packages", "MeshCore.plist"), "rb") as handle:
            text = plistlib.load(handle)["PreferenceSpecifiers"][0]["FooterText"]
        with open(os.path.join(ROOT, "MeshCore", "LICENSE"), encoding="utf-8") as handle:
            self.assertEqual(text.strip(), handle.read().strip())


if __name__ == "__main__":
    unittest.main()
