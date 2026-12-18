"""Both app Info.plists carry the usage descriptions iOS requires before it offers a capability."""

import os
import plistlib
import unittest

ROOT = os.path.join(os.path.dirname(__file__), "..", "..")
PLISTS = ("MC1/Info.plist", "MC1/Info-Debug.plist")
# Without a description iOS refuses the capability silently: with no Face ID text,
# the offline cache's device-owner check falls back to the passcode.
REQUIRED = (
    "NSFaceIDUsageDescription",
    "NSBluetoothAlwaysUsageDescription",
    "NSCameraUsageDescription",
    "NSLocationWhenInUseUsageDescription",
    "NSLocalNetworkUsageDescription",
)


def load(path):
    with open(os.path.join(ROOT, path), "rb") as f:
        return plistlib.load(f)


class InfoPlistUsageDescriptions(unittest.TestCase):
    def test_every_required_description_is_present_and_not_blank(self):
        for path in PLISTS:
            info = load(path)
            for key in REQUIRED:
                with self.subTest(plist=path, key=key):
                    self.assertIn(key, info)
                    self.assertTrue(str(info[key]).strip())

    def test_face_id_description_names_face_id(self):
        for path in PLISTS:
            with self.subTest(plist=path):
                self.assertIn("Face ID", load(path)["NSFaceIDUsageDescription"])

    def test_release_and_debug_descriptions_match(self):
        release, debug = (load(p) for p in PLISTS)
        for key in REQUIRED:
            with self.subTest(key=key):
                self.assertEqual(release[key], debug[key])


if __name__ == "__main__":
    unittest.main()
