"""The rebuilt slices of the speech engine replace their files without touching the rest of the archive."""
import importlib.util
import json
import plistlib
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest import mock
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


class ShippedSDKCheckTests(unittest.TestCase):
    """The check of the shipped archive refuses a changed score patch and a missing export."""

    def run_check(self, change=lambda package: None):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            source = ROOT / "Vendor/TranscribeCpp"
            package = root / "Vendor/TranscribeCpp"
            shutil.copytree(source / "Patches", package / "Patches")
            (package / "Artifacts").mkdir()
            for name in ("Package.swift", "Artifacts/manifest.json", "Artifacts/TranscribeCpp.xcframework.zip"):
                shutil.copy(source / name, package / name)
            script = root / "scripts/dev/check-transcribe-sdk.py"
            script.parent.mkdir(parents=True)
            shutil.copy(ROOT / "scripts/dev/check-transcribe-sdk.py", script)
            change(package)
            return subprocess.run([sys.executable, "-S", str(script)], capture_output=True, text=True)

    def test_the_shipped_archive_passes(self):
        result = self.run_check()
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_a_changed_score_patch_and_a_missing_export_are_refused(self):
        def edit_patch(package):
            with (package / "Patches/ctc-scores-v1.patch").open("a") as patch:
                patch.write("\n")

        def edit_gpu_patch(package):
            with (package / "Patches/gpu-failure-v1.patch").open("a") as patch:
                patch.write("\n")

        def expect_another_export(package):
            path = package / "Artifacts/manifest.json"
            manifest = json.loads(path.read_text())
            manifest["ctc_scores"]["exports"].append("transcribe_missing_export")
            path.write_text(json.dumps(manifest))

        for change, message in ((edit_patch, "ctc-scores-v1.patch changed"),
                                (edit_gpu_patch, "gpu-failure-v1.patch changed"),
                                (expect_another_export, "transcribe_missing_export")):
            result = self.run_check(change)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(message, result.stderr)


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

    def test_the_scores_and_a_mac_rebuild_are_recorded(self):
        manifest = {"artifact_sha256": "old", "patch_sha256": "encoder", "macos_framework_sha256": "mac",
                    "legacy_ios_files": {}, "new_exports": ["encoder"]}
        manifest["actual_model_probes"] = "ran the old binary"
        result = ios_slice.updated_manifest(manifest, "new", {"patch_sha256": "cpu"}, {},
                                            {"patch_sha256": "ctc"}, {"macos_framework_sha256": "mac2"})
        self.assertNotIn("actual_model_probes", result)
        self.assertIn("actual_model_probes", ios_slice.updated_manifest(manifest, "new", {}, {}))
        self.assertEqual(result["ctc_scores"], {"patch_sha256": "ctc"})
        self.assertEqual((result["macos_framework_sha256"], result["patch_sha256"], result["new_exports"]),
                         ("mac2", "encoder", ["encoder"]))
        self.assertNotIn("ctc_scores", ios_slice.updated_manifest(manifest, "new", {}, {}))


class ExportTests(unittest.TestCase):
    def test_only_the_score_functions_may_be_added(self):
        old = {"T _transcribe_run", "S _ggml_metallib_start"}
        added = {f"T _{name}" for name in ios_slice.sdk.CTC_EXPORTS}
        ios_slice.check_exports(old, old | added)
        ios_slice.check_exports(old | added, old | added)
        for wrong in (old, old | added | {"T _transcribe_secret"}, added, (old | added) - {"T _transcribe_run"}):
            with self.assertRaises(AssertionError):
                ios_slice.check_exports(old, wrong)


class PatchedSourceTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = Path(folder.name)
        self.origin = self.folder / "origin"
        self.origin.mkdir()
        self.git("init", "-q")
        (self.origin / "engine.c").write_text("one\ntwo\n")
        self.git("add", "engine.c")
        self.git("commit", "-qm", "engine")
        self.git("tag", "v0.1.2")
        self.patches = []
        for name, content in (("first", "one, patched\ntwo\n"), ("second", "one, patched\ntwo, patched\n")):
            (self.origin / "engine.c").write_text(content)
            patch = self.folder / f"{name}.patch"
            patch.write_text(self.git("diff") + "\n")
            self.git("add", "engine.c")
            self.patches.append(patch)
        self.base = self.git("rev-parse", "HEAD")

    def git(self, *args):
        command = ["git", "-C", str(self.origin), "-c", "user.name=Test", "-c", "user.email=test@example.com",
                   "-c", "commit.gpgsign=false", *args]
        return subprocess.check_output(command, text=True).strip()

    def test_the_patches_apply_in_order_and_an_edited_source_is_refused(self):
        source, log = self.folder / "source", self.folder / "clone.log"
        with mock.patch.object(ios_slice.sdk, "BASE_SHA", self.base), \
                mock.patch.object(ios_slice.sdk, "SOURCE_URL", str(self.origin)):
            self.assertEqual(ios_slice.sdk.patched_source(source, self.patches, log), source)
            self.assertEqual((source / "engine.c").read_text(), "one, patched\ntwo, patched\n")
            ios_slice.sdk.patched_source(source, self.patches, log)
            (source / "engine.c").write_text("edited\n")
            with self.assertRaises(subprocess.CalledProcessError):
                ios_slice.sdk.patched_source(source, self.patches, log)


@unittest.skipUnless(sys.platform == "darwin" and shutil.which("xcrun"), "needs the Apple tools")
class MacFrameworkTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = Path(folder.name)
        self.intel = self.library("intel", "x86_64", ["transcribe_run"])
        arm = self.library("arm", "arm64", ["transcribe_run"])
        self.scores = self.library("scores", "arm64", ["transcribe_run", *ios_slice.sdk.CTC_EXPORTS])
        framework = self.folder / "staging" / ios_slice.ROOT / ios_slice.MAC_FRAMEWORK
        version = framework / "Versions/A"
        (version / "Headers").mkdir(parents=True)
        (version / "Resources").mkdir()
        (version / "Headers/transcribe.h").write_text("old header\n")
        (version / "Resources/Info.plist").write_bytes(plistlib.dumps(
            {"CFBundleExecutable": "CTranscribe", "CFBundleIdentifier": "test.CTranscribe", "CFBundlePackageType": "FMWK"}))
        ios_slice.command(["lipo", "-create", arm, self.intel, "-output", version / "CTranscribe"])
        (framework / "Versions/Current").symlink_to("A")
        for name in ("CTranscribe", "Headers", "Resources"):
            (framework / name).symlink_to(f"Versions/Current/{name}")
        ios_slice.command(["codesign", "--force", "--sign", "-", "--timestamp=none", framework])
        # The manifest pins the Intel code of the signed framework without its signature.
        ios_slice.command(["lipo", version / "CTranscribe", "-thin", "x86_64", "-output", self.folder / "shipped-intel"])
        self.shipped_intel = ios_slice.unsigned_sha(self.folder / "shipped-intel", self.folder)
        self.archive = self.folder / "sdk.zip"
        ios_slice.command(["/usr/bin/zip", "-qryX", self.archive, ios_slice.ROOT.rstrip("/")], cwd=self.folder / "staging")

    def library(self, name, arch, functions):
        source = self.folder / f"{name}.c"
        source.write_text("".join(f"int {function}(void) {{ return 1; }}\n" for function in functions))
        library = self.folder / f"{name}.dylib"
        ios_slice.command(["xcrun", "clang", "-arch", arch, "-dynamiclib", source, "-o", library,
                           "-install_name", "@rpath/CTranscribe.framework/Versions/Current/CTranscribe"])
        return library

    def test_the_apple_silicon_code_and_header_change_and_the_intel_code_stays(self):
        changed = ios_slice.mac_framework(self.archive, self.scores, "new header\n", self.shipped_intel, self.folder)
        prefix = ios_slice.ROOT + ios_slice.MAC_FRAMEWORK + "/Versions/A/"
        self.assertEqual(set(changed), {prefix + name for name in
                                        ("CTranscribe", "Headers/transcribe.h", "Resources/Info.plist",
                                         "_CodeSignature/CodeResources")})
        self.assertEqual(changed[prefix + "Headers/transcribe.h"], b"new header\n")
        binary = self.folder / "rebuilt"
        binary.write_bytes(changed[prefix + "CTranscribe"])
        arm = self.folder / "rebuilt-arm64"
        ios_slice.command(["lipo", binary, "-thin", "arm64", "-output", arm])
        self.assertIn("T _transcribe_get_ctc_log_probs", ios_slice.symbols(arm))
        ios_slice.command(["lipo", binary, "-thin", "x86_64", "-output", self.folder / "rebuilt-intel"])
        self.assertEqual(ios_slice.unsigned_sha(self.folder / "rebuilt-intel", self.folder), self.shipped_intel)

    def test_other_intel_code_is_refused(self):
        with self.assertRaises(AssertionError):
            ios_slice.mac_framework(self.archive, self.scores, "header\n", "0" * 64, self.folder)

    def test_the_device_framework_takes_the_new_binary_and_header(self):
        framework = self.folder / "device" / ios_slice.ROOT / ios_slice.FRAMEWORK
        (framework / "Headers").mkdir(parents=True)
        (framework / "Headers/transcribe.h").write_text("old header\n")
        (framework / "Info.plist").write_bytes(plistlib.dumps(
            {"CFBundleExecutable": "CTranscribe", "CFBundleIdentifier": "test.CTranscribe", "CFBundlePackageType": "FMWK"}))
        shutil.copy2(self.library("device", "arm64", ["transcribe_run"]), framework / "CTranscribe")
        ios_slice.command(["codesign", "--force", "--sign", "-", "--timestamp=none", framework])
        archive = self.folder / "device.zip"
        ios_slice.command(["/usr/bin/zip", "-qryX", archive, ios_slice.ROOT.rstrip("/")], cwd=self.folder / "device")
        changed = ios_slice.signed_framework(archive, self.scores, "new header\n", self.folder)
        prefix = ios_slice.ROOT + ios_slice.FRAMEWORK + "/"
        self.assertEqual(changed[prefix + "Headers/transcribe.h"], b"new header\n")
        self.assertIn(b"_transcribe_get_ctc_log_probs", changed[prefix + "CTranscribe"])
        self.assertIn(prefix + "_CodeSignature/CodeResources", changed)
        with self.assertRaises(AssertionError):
            ios_slice.signed_framework(archive, self.library("plain", "arm64", ["transcribe_run"]),
                                       "header\n", self.folder)


if __name__ == "__main__":
    unittest.main()
