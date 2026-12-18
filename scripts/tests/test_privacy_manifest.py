"""The privacy manifest declares what the MECON Backend collects, and Info.plist drops the legacy Bluetooth key."""

import os
import plistlib
import unittest

ROOT = os.path.join(os.path.dirname(__file__), "..", "..")
MANIFEST = "MC1/Resources/PrivacyInfo.xcprivacy"
INFO_PLISTS = ("MC1/Info.plist", "MC1/Info-Debug.plist")
PREFIX = "NSPrivacyCollectedDataType"
# The Backend the user signs in to counts as the developer collecting data (Issue #89).
COLLECTED = ("EmailAddress", "EmailsOrTextMessages", "UserID")


def load(path):
    with open(os.path.join(ROOT, path), "rb") as f:
        return plistlib.load(f)


class PrivacyManifest(unittest.TestCase):
    def setUp(self):
        self.manifest = load(MANIFEST)
        self.collected = {e[PREFIX]: e for e in self.manifest["NSPrivacyCollectedDataTypes"]}

    def test_backend_data_types_are_declared_exactly_once(self):
        declared = [e[PREFIX] for e in self.manifest["NSPrivacyCollectedDataTypes"]]
        self.assertEqual(sorted(declared), sorted(PREFIX + t for t in COLLECTED))

    def test_each_type_is_linked_not_tracking_and_for_app_functionality(self):
        for t in COLLECTED:
            with self.subTest(type=t):
                entry = self.collected[PREFIX + t]
                self.assertIs(entry[PREFIX + "Linked"], True)
                self.assertIs(entry[PREFIX + "Tracking"], False)
                self.assertEqual(entry[PREFIX + "Purposes"], [PREFIX + "PurposeAppFunctionality"])

    def test_app_does_not_track(self):
        self.assertIs(self.manifest["NSPrivacyTracking"], False)
        self.assertEqual(self.manifest["NSPrivacyTrackingDomains"], [])


class LegacyBluetoothKey(unittest.TestCase):
    def test_peripheral_usage_description_is_gone(self):
        for path in INFO_PLISTS:
            with self.subTest(plist=path):
                self.assertNotIn("NSBluetoothPeripheralUsageDescription", load(path))

    def test_project_yml_does_not_re_add_it(self):
        with open(os.path.join(ROOT, "project.yml")) as f:
            self.assertNotIn("NSBluetoothPeripheralUsageDescription", f.read())


if __name__ == "__main__":
    unittest.main()
