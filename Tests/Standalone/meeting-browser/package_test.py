"""Run with python3 -B Tests/Standalone/meeting-browser/package_test.py."""
import hashlib
import json
import os
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile
import unittest
import zipfile


TOOL = Path(__file__).resolve().parents[3] / "tools/meeting-browser/package.py"
PACKAGE = runpy.run_path(str(TOOL))
version_key = PACKAGE["version_key"]
package = PACKAGE["package"]


class VersionTests(unittest.TestCase):
    def test_numeric_comparison_and_zero_padding(self):
        self.assertLess(version_key("0.9.65535.65535"), version_key("0.10"))
        self.assertEqual(version_key("1"), version_key("1.0.0.0"))
        self.assertLess(version_key("1.0.0"), version_key("1.0.0.1"))

    def test_invalid(self):
        for value in (None, 1, "", "0", "0.0.0.0", "1.", "01", "1.00", "-1", "1.beta",
                      "1.2.3.4.5", "1.65536", "2.٣", "2\n"):
            with self.subTest(value=value), self.assertRaises(ValueError):
                version_key(value)


class PackageTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name) / "tools" / "extension"
        self.output = self.root.parent / "release.zip"
        self.root.mkdir(parents=True)
        self.license = Path(temp.name) / "LICENSE"
        self.license.write_bytes((TOOL.parents[2] / "LICENSE").read_bytes())
        self.icons = {str(s): f"icons/{s}.png" for s in (16, 20, 24, 32, 48, 128)}
        self.manifest = {
            "name": "Pichi Voice", "version": "0.3.0", "manifest_version": 3, "minimum_chrome_version": "106",
            "default_locale": "en", "description": "__MSG_description__", "icons": self.icons,
            "action": {"default_popup": "popup.html", "default_title": "__MSG_actionTitle__",
                       "default_icon": self.icons},
            "incognito": "not_allowed", "permissions": ["nativeMessaging"], "background": {"service_worker": "worker.js"},
            "content_scripts": [{
                "matches": [
                    "https://meet.google.com/*", "https://telemost.yandex.ru/*", "https://telemost.yandex.com/*",
                    "https://*.ktalk.ru/*", "https://teams.microsoft.com/*", "https://teams.live.com/*",
                    "https://*.zoom.us/*",
                ],
                "js": ["routing.js", "sensors.js", "content.js"], "run_at": "document_idle", "all_frames": False,
            }],
        }
        self.files = {
            "manifest.json": json.dumps(self.manifest).encode(),
            "popup.html": (b'<link rel="stylesheet" href="popup.css"><img src="icons/32.png">'
                           b'<a href="https://example.org/">Help</a><script src="popup.js"></script>'),
            "popup.css": b"body { margin: 0 }",
            "popup.js": b"document.title = 'Test';",
            "worker.js": b"importScripts('routing.js');",
            "routing.js": b"const route = true;",
            "sensors.js": b"const connected = false;",
            "content.js": b"if (route && connected) console.log('ok');",
            "_locales/en/messages.json": b'{"description":{"message":"Test"},"actionTitle":{"message":"Show"}}',
            "_locales/ru/messages.json": '{"description":{"message":"Тест"},"actionTitle":{"message":"Показать"}}'.encode(),
        }
        for path in self.icons.values():
            self.files[path] = (TOOL.parent / path).read_bytes()
        for name, data in self.files.items():
            path = self.root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data)

    def test_cli_builds_reproducible_allowlisted_package(self):
        script = self.root / "package.py"
        script.write_bytes(TOOL.read_bytes())
        for name in ("install.py", ".env", "host.swift", "store/preview.png", "private.pem", "icons/extra.png"):
            path = self.root / name
            path.parent.mkdir(exist_ok=True)
            path.write_text("not for release")
        command = [sys.executable, "-B", str(script), "--output", str(self.output)]
        result = subprocess.run(command, capture_output=True, text=True, check=True, cwd=self.root.parent)
        self.assertIn("0.3.0", result.stdout)
        self.assertIn(hashlib.sha256(self.output.read_bytes()).hexdigest(), result.stdout)
        with zipfile.ZipFile(self.output) as archive:
            self.assertCountEqual(archive.namelist(), [*self.files, "LICENSE.txt", "NOTICE.txt"])
            self.assertEqual(archive.read("LICENSE.txt"), self.license.read_bytes())
            self.assertIn(b"General Public License version 3", archive.read("NOTICE.txt"))
            for entry in archive.infolist():
                if entry.filename in self.files:
                    self.assertEqual(archive.read(entry), self.files[entry.filename])
                self.assertEqual(entry.external_attr >> 16, 0o100644)
        os.utime(self.root / "worker.js", (1, 1))
        another = self.root.parent / "another.zip"
        package(self.root, another, "0.2.0")
        self.assertEqual(self.output.read_bytes(), another.read_bytes())
        previous = subprocess.run(command + ["--previous-version", "0.3"], capture_output=True, text=True)
        self.assertNotEqual(previous.returncode, 0)
        self.assertIn("Version must increase", previous.stderr)

    def test_missing_changed_or_symlinked_license_is_not_distributed(self):
        self.license.unlink()
        with self.assertRaises(ValueError):
            package(self.root, self.output)
        self.license.write_bytes(b"other data")
        with self.assertRaises(ValueError):
            package(self.root, self.output)
        self.license.unlink()
        self.license.symlink_to(TOOL.parents[2] / "LICENSE")
        with self.assertRaises(ValueError):
            package(self.root, self.output)
        self.assertFalse(self.output.exists())

    def test_version_must_increase_and_repeat_cannot_replace_output(self):
        for old in ("0.3", "0.3.0.1", "1", "0.2.00"):
            with self.subTest(previous=old), self.assertRaises(ValueError):
                package(self.root, self.output, old)
        self.assertFalse(self.output.exists())
        self.output.write_bytes(b"saved release")
        with self.assertRaises(FileExistsError):
            package(self.root, self.output)
        self.assertEqual(self.output.read_bytes(), b"saved release")
        self.assertCountEqual(self.root.parent.iterdir(), [self.root, self.output])

    def reject(self, name, data):
        path = self.root / name
        path.write_bytes(data)
        with self.assertRaises(ValueError):
            package(self.root, self.output)
        self.assertFalse(self.output.exists())
        path.write_bytes(self.files[name])

    def test_manifest_changes_require_review(self):
        script = self.manifest["content_scripts"][0]
        for change in ({"name": "Meeting Signals"}, {"version": "0.2.01"}, {"manifest_version": 2},
                       {"key": "test"}, {"update_url": "https://example.org/"}, {"host_permissions": ["<all_urls>"]},
                       {"permissions": ["nativeMessaging", "tabs"]}, {"web_accessible_resources": []},
                       {"background": {"service_worker": "different.js"}},
                       {"content_scripts": [dict(script, matches=["<all_urls>"])]},
                       {"content_scripts": [dict(script, all_frames=True)]}):
            with self.subTest(keys=change.keys()):
                self.reject("manifest.json", json.dumps({**self.manifest, **change}).encode())
        self.reject("manifest.json", b'{"key":"x","key":"y"}')
        self.reject("manifest.json", b'{"name":"other",' + self.files["manifest.json"][1:])

    def test_incomplete_or_linked_source(self):
        other_root = self.root.parent / "link"
        other_root.symlink_to(self.root, target_is_directory=True)
        with self.assertRaises(ValueError):
            package(other_root, self.output)
        path = self.root / "worker.js"
        self.reject("worker.js", b"")
        path.unlink()
        with self.assertRaises(ValueError):
            package(self.root, self.output)
        path.symlink_to(self.root / "content.js")
        with self.assertRaises(ValueError):
            package(self.root, self.output)
        path.unlink()
        path.write_bytes(self.files[path.name])
        icons = self.root / "icons"
        icons.rename(self.root / "elsewhere")
        icons.symlink_to(self.root / "elsewhere", target_is_directory=True)
        with self.assertRaises(ValueError):
            package(self.root, self.output)
        self.assertFalse(self.output.exists())

    def test_locales_assets_and_dependencies(self):
        locale = "_locales/ru/messages.json"
        self.reject(locale, b"{}")
        self.reject(locale, self.files[locale].replace("Тест".encode(), b"x" * 133))
        self.reject(locale, self.files[locale].replace("Тест".encode(), b" "))
        self.reject("icons/128.png", self.files["icons/16.png"])
        self.reject("popup.html", b'<script src="https://example.org/script.js"></script>')
        self.reject("popup.html", b'<html lang="en"></html>')
        self.reject("popup.html", self.files["popup.html"] + b'<meta http-equiv="refresh" content="0;url=https://example.org/">')
        self.reject("popup.html", b'<script>alert(1)</script>')
        self.reject("popup.html", b'<img src="//example.org/image.png">')
        self.reject("popup.html", b'<button onclick="submit()">Test</button>')
        self.reject("popup.css", b'@import "https://example.org/file.css"')
        self.reject("worker.js", b"importScripts(remotePath)")
        self.reject("content.js", b"fetch(remotePath)")
        self.reject("popup.js", b"eval(message)")


if __name__ == "__main__":
    unittest.main()
