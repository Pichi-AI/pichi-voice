#!/usr/bin/env python3
"""The iPhone and iPad app icons: what the catalogs declare and what the renderer writes."""

import json
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
import zlib

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/dev/render-app-icons.swift"
ICON_SETS = {
    "Sources/Mobile/AppIconSource":
        ("Sources/Mobile/Resources/MobileAssets.xcassets/MobileAppIcon.appiconset", "icon-1024"),
}
APPEARANCES = {None: ("", "icon.svg"), "dark": ("-dark", "icon-dark.svg"), "tinted": ("-tinted", "icon-tinted.svg")}
RGB, RGBA = 2, 6


def png_chunks(path):
    data = path.read_bytes()
    assert data[:8] == b"\x89PNG\r\n\x1a\n", f"{path} is not a PNG"
    offset = 8
    while offset < len(data):
        length, kind = struct.unpack(">I4s", data[offset:offset + 8])
        yield kind, data[offset + 8:offset + 8 + length]
        offset += length + 12


def png_facts(path):
    chunks = list(png_chunks(path))
    width, height, depth, color = struct.unpack(">IIBB", chunks[0][1][:10])
    kinds = {kind for kind, _ in chunks}
    return width, height, depth, color, bool(kinds & {b"sRGB", b"iCCP"}), b"tRNS" in kinds


def first_pixel(path):
    """The top left pixel. Every PNG filter leaves the first pixel of the first row as it is."""
    chunks = list(png_chunks(path))
    color = chunks[0][1][9]
    row = zlib.decompress(b"".join(body for kind, body in chunks if kind == b"IDAT"))
    return tuple(row[1:1 + (4 if color == RGBA else 3)])


class CommittedIconTests(unittest.TestCase):
    def test_catalogs_declare_three_appearances_with_matching_files(self):
        for sources, (catalog, name) in ICON_SETS.items():
            images = json.loads((ROOT / catalog / "Contents.json").read_text())["images"]
            declared = {}
            for image in images:
                self.assertEqual((image["idiom"], image["platform"], image["size"]),
                                 ("universal", "ios", "1024x1024"), catalog)
                appearance = image.get("appearances", [None])[0]
                if appearance:
                    self.assertEqual(appearance["appearance"], "luminosity", catalog)
                declared[appearance and appearance["value"]] = image["filename"]
            self.assertEqual(declared, {value: f"{name}{suffix}.png" for value, (suffix, _) in APPEARANCES.items()})
            for value, (suffix, source) in APPEARANCES.items():
                self.assertTrue((ROOT / sources / source).is_file(), f"{sources}/{source}")
                width, height, depth, color, profile, transparency = png_facts(ROOT / catalog / f"{name}{suffix}.png")
                self.assertEqual((width, height, depth, profile, transparency), (1024, 1024, 8, True, False))
                self.assertEqual(color, RGBA if value else RGB, f"{catalog} {value or 'default'}")


@unittest.skipUnless(sys.platform == "darwin" and shutil.which("swift"), "Requires Swift and AppKit")
class RendererTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        for sources, (catalog, _) in ICON_SETS.items():
            (self.root / sources).mkdir(parents=True)
            (self.root / catalog).mkdir(parents=True)
            for value, (_, source) in APPEARANCES.items():
                ground = "" if value else '<rect width="8" height="8" fill="#FF0000"/>'
                (self.root / sources / source).write_text(
                    '<svg xmlns="http://www.w3.org/2000/svg" width="8" height="8" viewBox="0 0 8 8">'
                    f'{ground}<circle cx="4" cy="4" r="2" fill="#FFFFFF"/></svg>')

    def render(self):
        return subprocess.run(["swift", str(SCRIPT), str(self.root)], capture_output=True, text=True, timeout=300)

    def test_default_is_opaque_and_other_appearances_stay_transparent(self):
        result = self.render()
        self.assertEqual(result.returncode, 0, result.stderr)
        for catalog, name in ICON_SETS.values():
            for value, (suffix, _) in APPEARANCES.items():
                path = self.root / catalog / f"{name}{suffix}.png"
                width, height, _, color, profile, _ = png_facts(path)
                self.assertEqual((width, height, color, profile), (1024, 1024, RGBA if value else RGB, True))
                pixel = first_pixel(path)
                if value:
                    self.assertEqual(pixel[3], 0, f"{path.name} background must be transparent")
                else:
                    self.assertGreater(pixel[0], 240)
                    self.assertLess(max(pixel[1:]), 40)

    def test_missing_source_fails_with_its_path(self):
        (self.root / "Sources/Mobile/AppIconSource/icon-dark.svg").unlink()
        result = self.render()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("icon-dark.svg", result.stderr)


if __name__ == "__main__":
    unittest.main()
