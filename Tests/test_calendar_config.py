"""Test the private Xcode input and final application check without real provider IDs."""
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest


class CalendarConfigTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name).resolve()
        self.script = self.root / "scripts/dev/calendar-config.py"
        self.script.parent.mkdir(parents=True)
        shutil.copyfile(Path(__file__).resolve().parents[1] / "scripts/dev/calendar-config.py", self.script)
        self.source = self.root / "approved.xcconfig"
        self.output = self.root / ".build/private/pichi-native-calendars.xcconfig"
        self.app = self.root / "Test Voice.app"
        (self.app / "Contents").mkdir(parents=True)
        self.google = "123-example.apps.googleusercontent.com"
        self.scheme = "com.googleusercontent.apps.123-example"
        self.outlook = "11111111-1111-4111-a111-111111111111"
        self.yandex = "a" * 32
        self.values = {
            "PICHI_CALENDAR_GOOGLE_ID": self.google,
            "PICHI_CALENDAR_OUTLOOK_ID": self.outlook,
            "PICHI_CALENDAR_YANDEX_ID": self.yandex,
        }
        self.info = {
            "CFBundleIdentifier": "ai.pichi.voice",
            "PichiCalendar.google": self.google,
            "PichiCalendar.outlook": self.outlook,
            "PichiCalendar.yandex": self.yandex,
            "CFBundleURLTypes": [
                {"CFBundleURLSchemes": ["ai.pichi.voice"]},
                {"CFBundleURLSchemes": ["msauth.ai.pichi.voice", self.scheme]},
            ],
        }
        self.contents = "".join(f"{key} = {value}\n" for key, value in self.values.items())
        self.source.write_text(self.contents)

    def run_tool(self, *args, ok=True):
        result = subprocess.run(
            [sys.executable, "-B", "-S", self.script, "--registrations", self.source, *args],
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
        )
        for value in [*self.values.values(), self.scheme, "PRIVATE_MARKER"]:
            self.assertNotIn(value, result.stdout)
        self.assertEqual(result.returncode, 0 if ok else 1, result.stdout)

    def verify(self, info, ok):
        (self.app / "Contents/Info.plist").write_bytes(plistlib.dumps(info, fmt=plistlib.FMT_BINARY))
        self.run_tool("--verify", self.app, ok=ok)

    def test_composes_without_copying_analytics_and_rejects_stale_values(self):
        self.run_tool("--prepare")
        self.assertEqual(self.output.stat().st_mode & 0o777, 0o600)
        self.assertEqual(self.output.read_text(), self.contents + f"PICHI_CALENDAR_GOOGLE_SCHEME = {self.scheme}\n")
        self.run_tool("--prepare", "--with-analytics", ok=False)
        self.assertFalse(self.output.exists())
        base = self.output.parent / "pichi-posthog.xcconfig"
        base.write_text("SYNTHETIC = PRIVATE_MARKER\n")
        self.run_tool("--prepare", "--with-analytics")
        self.assertTrue(self.output.read_text().startswith('#include "pichi-posthog.xcconfig"\n'))
        self.assertNotIn("PRIVATE_MARKER", self.output.read_text())
        self.source.write_text(self.contents + 'SIGNING_KEY = PRIVATE_MARKER\n')
        self.run_tool("--prepare", ok=False)
        self.assertFalse(self.output.exists())
        self.assertEqual(base.read_text(), "SYNTHETIC = PRIVATE_MARKER\n")

    def test_unexpected_settings_and_invalid_values_cannot_enter_the_build(self):
        for value in [
            "", "PICHI_CALENDAR_GOOGLE_SCHEME = invalid", self.contents * 2,
            self.contents + '#include "other.xcconfig"', self.contents + "PICHI_CALENDAR_GOOGLE_SCHEME = wrong",
            self.contents.replace(self.google, "$(PRODUCT_BUNDLE_IDENTIFIER)"),
            self.contents.replace(self.yandex, "a" * 33), self.contents.replace(self.outlook, "0" * 8 + "-0000-0000-0000-000000000000"),
        ]:
            self.source.write_text(value)
            self.run_tool("--prepare", ok=False)
            self.assertFalse(self.output.exists())

    def test_verifies_exact_approved_clients_and_all_three_return_schemes(self):
        self.verify(self.info, True)
        for provider in ["google", "yandex", "outlook"]:
            for value in ["", "unexpected"]:
                self.verify({**self.info, "PichiCalendar." + provider: value}, False)
        for scheme in ["ai.pichi.voice", "msauth.ai.pichi.voice", self.scheme]:
            entries = [{"CFBundleURLSchemes": [s for s in group["CFBundleURLSchemes"] if s != scheme]}
                       for group in self.info["CFBundleURLTypes"]]
            self.verify({**self.info, "CFBundleURLTypes": entries}, False)
        self.verify({**self.info, "CFBundleIdentifier": "ai.pichi.voice.debug"}, False)
        self.verify({**self.info, "CFBundleURLTypes": "invalid"}, False)
        self.verify({**self.info, "CFBundleURLTypes": [{"CFBundleURLSchemes": [None]}]}, False)

    def test_explicit_subset_does_not_allow_undeclared_clients(self):
        self.source.write_text(f"PICHI_CALENDAR_GOOGLE_ID = {self.google}\n")
        self.verify(self.info, False)
        self.verify({**self.info, "PichiCalendar.outlook": "", "PichiCalendar.yandex": ""}, True)

    def test_rejects_linked_output_directory(self):
        outside = self.root / "unrelated"
        outside.mkdir()
        self.output.parent.parent.mkdir()
        self.output.parent.symlink_to(outside)
        marker = outside / self.output.name
        marker.write_text("untouched")
        self.run_tool("--prepare", ok=False)
        self.assertEqual(marker.read_text(), "untouched")


if __name__ == "__main__":
    unittest.main()
