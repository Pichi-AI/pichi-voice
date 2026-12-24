"""The device slice of the speech engine is replaced without touching the rest of the archive."""
import importlib.util
from pathlib import Path
import stat
import tempfile
import unittest
import zipfile

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("ios_slice", ROOT / "Vendor/TranscribeCpp/scripts/build-ios-slice.py")
ios_slice = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ios_slice)


class ReplaceEntriesTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.old, self.new = Path(folder.name) / "old.zip", Path(folder.name) / "new.zip"
        with zipfile.ZipFile(self.old, "w", zipfile.ZIP_DEFLATED) as bundle:
            bundle.writestr("sdk/", b"")
            bundle.writestr("sdk/mac", b"mac" * 1000)
            link = zipfile.ZipInfo("sdk/current", (2026, 11, 2, 16, 55, 0))
            link.create_system, link.external_attr = 3, (stat.S_IFLNK | 0o755) << 16
            bundle.writestr(link, b"mac")
            bundle.writestr("sdk/phone", b"slow")

    def test_only_the_named_entries_change(self):
        ios_slice.replace_entries(self.old, self.new, {"sdk/phone": b"quick"})
        with zipfile.ZipFile(self.old) as old, zipfile.ZipFile(self.new) as new:
            self.assertEqual(old.namelist(), new.namelist())
            for before, after in zip(old.infolist(), new.infolist()):
                self.assertEqual((before.external_attr, before.date_time, before.create_system),
                                 (after.external_attr, after.date_time, after.create_system))
                expected = b"quick" if before.filename == "sdk/phone" else old.read(before)
                self.assertEqual(new.read(after), expected)
            self.assertTrue(stat.S_ISLNK(new.getinfo("sdk/current").external_attr >> 16))

    def test_the_same_input_gives_the_same_archive(self):
        ios_slice.replace_entries(self.old, self.new, {"sdk/phone": b"quick"})
        first = self.new.read_bytes()
        ios_slice.replace_entries(self.old, self.new, {"sdk/phone": b"quick"})
        self.assertEqual(first, self.new.read_bytes())

    def test_an_unknown_name_is_refused(self):
        with self.assertRaises(AssertionError):
            ios_slice.replace_entries(self.old, self.new, {"sdk/tablet": b"quick"})


class HomeFolderTests(unittest.TestCase):
    def test_folders_of_the_building_mac_are_found_anywhere_in_the_library(self):
        self.assertEqual(ios_slice.home_folders(b"\x00transcribe.cpp/ggml/src/ggml.c\x00/usr/lib/libc++.1.dylib\x00"), set())
        self.assertEqual(ios_slice.home_folders(b"\x00/Users/someone/engine/ggml.c\x00at /Users/someone/b.cpp\xff"),
                         {"/Users/someone/engine/ggml.c", "/Users/someone/b.cpp"})


class ManifestTests(unittest.TestCase):
    def test_the_device_slice_moves_out_of_the_official_files(self):
        manifest = {"artifact_sha256": "old", "patch_sha256": "encoder", "legacy_platforms": "all",
                    "legacy_ios_files": {"ios-arm64": {"a": "1"}, "ios-arm64_x86_64-simulator": {"b": "2"}}}
        result = ios_slice.updated_manifest(manifest, "new", {"patch_sha256": "cpu"}, {"ios-arm64/a": "3"})
        self.assertEqual(result["artifact_sha256"], "new")
        self.assertEqual(result["patch_sha256"], "encoder")
        self.assertEqual(result["legacy_ios_files"], {"ios-arm64_x86_64-simulator": {"b": "2"}})
        self.assertEqual(result["ios_cpu"], {"patch_sha256": "cpu", "files": {"ios-arm64/a": "3"}})
        self.assertIn("ios-arm64", manifest["legacy_ios_files"], "the input stays as it was")
        again = ios_slice.updated_manifest(result, "newer", {"patch_sha256": "cpu2"}, {"ios-arm64/a": "4"})
        self.assertEqual(again["ios_cpu"], {"patch_sha256": "cpu2", "files": {"ios-arm64/a": "4"}})


if __name__ == "__main__":
    unittest.main()
