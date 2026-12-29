"""Build a reproducible Pichi Voice Chrome Web Store ZIP from this directory."""
import argparse
import hashlib
from html.parser import HTMLParser
import io
import json
import os
from pathlib import Path
import re
import tempfile
import zipfile


ICONS = {str(size): f"icons/{size}.png" for size in (16, 20, 24, 32, 48, 128)}
LOCALES = ("_locales/en/messages.json", "_locales/ru/messages.json")
SCRIPTS = ["routing.js", "sensors.js", "content.js"]
FILES = ("manifest.json", *SCRIPTS, "worker.js", "popup.html", "popup.css", "popup.js", *ICONS.values(), *LOCALES)

# Changes to site access, entry points, or permissions need explicit review.
MANIFEST = {
    "manifest_version": 3,
    "minimum_chrome_version": "106",
    "name": "Pichi Voice",
    "default_locale": "en",
    "description": "__MSG_description__",
    "icons": ICONS,
    "action": {"default_title": "__MSG_actionTitle__", "default_icon": ICONS, "default_popup": "popup.html"},
    "permissions": ["nativeMessaging"],
    "incognito": "not_allowed",
    "background": {"service_worker": "worker.js"},
    "content_scripts": [{
        "matches": [
            "https://meet.google.com/*",
            "https://telemost.yandex.ru/*",
            "https://telemost.yandex.com/*",
            "https://*.ktalk.ru/*",
            "https://teams.microsoft.com/*",
            "https://teams.live.com/*",
            "https://*.zoom.us/*",
        ],
        "js": SCRIPTS,
        "run_at": "document_idle",
        "all_frames": False,
    }],
}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def version_key(version):
    """Chrome compares up to four numeric parts, with missing parts equal to 0."""
    require(isinstance(version, str), "Missing Chrome version string")
    parts = version.split(".")
    require(1 <= len(parts) <= 4 and all(re.fullmatch(r"0|[1-9][0-9]{0,4}", p) for p in parts),
            "Invalid Chrome version")
    numbers = tuple(map(int, parts))
    require(0 < max(numbers) <= 65535, "Chrome version out of range")
    return numbers + (0,) * (4 - len(numbers))


def unique_object(pairs):
    result = dict(pairs)
    require(len(result) == len(pairs), "Duplicate JSON key")
    return result


def load_json(raw):
    result = json.loads(raw.decode("utf-8"), object_pairs_hook=unique_object)
    require(isinstance(result, dict), "Expected JSON object")
    return result


class PopupParser(HTMLParser):
    def __init__(self):
        super().__init__()
        self.scripts = []

    def handle_starttag(self, tag, attrs):
        attributes = dict(attrs)
        require(len(attrs) == len(attributes), "Duplicate popup attribute")
        require(tag not in ("base", "object", "embed", "iframe", "frame"), "Unexpected embedded popup content")
        if tag == "script":
            self.scripts.append(attributes.get("src"))
        if tag == "meta":
            require((attributes.get("http-equiv") or "").lower() != "refresh", "Unexpected popup redirect")
        for key, value in attrs:
            require(not key.startswith("on") and key not in ("srcset", "srcdoc"), "Unexpected popup attribute")
            if key in ("src", "href", "xlink:href"):
                require((tag == "a" and key == "href" and (value or "").startswith("https://"))
                        or (tag == "script" and key == "src" and value == "popup.js")
                        or (tag == "link" and key == "href" and value == "popup.css")
                        or (tag == "img" and key == "src" and value in ICONS.values()),
                        "Unexpected popup resource")


def validate(files, previous):
    manifest = load_json(files["manifest.json"])
    version = manifest.pop("version", None)
    current = version_key(version)
    if previous is not None:
        require(current > version_key(previous), "Version must increase")
    require(json.dumps(manifest, sort_keys=True) == json.dumps(MANIFEST, sort_keys=True),
            "Unexpected manifest fields or values. Review the extension contract in package.py")

    en, ru = (load_json(files[name]) for name in LOCALES)
    require(en.keys() == ru.keys() and {"description", "actionTitle"} <= en.keys(), "Locale keys do not match")
    for locale in (en, ru):
        for entry in locale.values():
            require(isinstance(entry, dict) and isinstance(entry.get("message"), str)
                    and entry["message"].strip(), "Empty locale message")
        require(len(locale["description"]["message"]) <= 132, "Description exceeds 132 characters")

    for size, path in ICONS.items():
        start = b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR" + int(size).to_bytes(4, "big") * 2
        require(files[path].startswith(start), f"Wrong PNG header or dimensions in {path}")

    # Catch accidental external dependencies. The source still needs review.
    popup = PopupParser()
    popup.feed(files["popup.html"].decode())
    popup.close()
    require(popup.scripts == ["popup.js"], "Expected one local popup.js script")
    require(not re.search(r"@import|\burl\s*\(", files["popup.css"].decode(), re.I), "External CSS dependency")
    for name in (*SCRIPTS, "worker.js", "popup.js"):
        source = files[name].decode()
        require(not re.search(r"""https?://|\b(?:fetch|eval|Function|import|WebSocket|XMLHttpRequest|sendBeacon)\s*\("""
                              r"""|\bimportScripts\s*\((?!\s*['"]routing\.js['"]\s*\))""", source),
                f"Review dynamic code or network dependency in {name}")
    return version


def package(root, output, previous=None):
    require(output.suffix == ".zip", "Specify a new .zip file")
    require(root.is_dir() and not root.is_symlink(), "Expected a regular source directory")
    files = {}
    for name in FILES:
        path = root
        for part in Path(name).parts:
            path = path / part
            require(not path.is_symlink(), f"Symlink in {name}")
        require(path.is_file(), f"Missing regular file {name}")
        files[name] = path.read_bytes()
        require(files[name], f"Empty file {name}")

    version = validate(files, previous)
    license_path = root.parent.parent / "LICENSE"
    require(license_path.is_file() and not license_path.is_symlink(), "Missing project license")
    license_bytes = license_path.read_bytes()
    require(hashlib.sha256(license_bytes).hexdigest() ==
            "3972dc9744f6499f0f9b2dbf76696f2ae7ad8af9b23dde66d6af86c9dfb36986",
            "Review the project license before publishing")
    files["LICENSE.txt"] = license_bytes
    files["NOTICE.txt"] = (
        "Pichi Voice for Chrome\n"
        "Distributed under the GNU General Public License version 3. See LICENSE.txt.\n"
        "This extension comes without any warranty, to the extent permitted by law.\n"
        "Source and build instructions: https://github.com/Pichi-AI/pichi-voice\n"
    ).encode("utf-8")
    buffer = io.BytesIO()
    with zipfile.ZipFile(buffer, "w") as archive:
        # A fixed timestamp and stored bytes avoid host mtimes and compressor differences.
        for name, content in files.items():
            entry = zipfile.ZipInfo(name)
            entry.create_system = 3
            entry.external_attr = 0o100644 << 16
            archive.writestr(entry, content)
    data = buffer.getvalue()
    with tempfile.TemporaryDirectory(dir=output.parent) as scratch:
        ready = Path(scratch) / "extension.zip"
        ready.write_bytes(data)
        os.link(ready, output)  # Publish a complete file without replacing a previous upload.
    return version, hashlib.sha256(data).hexdigest()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", required=True, type=Path, help="New .zip path in an existing directory")
    parser.add_argument("--previous-version", help="Version of the previous upload for the same store item")
    args = parser.parse_args()
    try:
        version, digest = package(Path(__file__).absolute().parent, args.output, args.previous_version)
    except (OSError, ValueError) as error:
        parser.error(str(error))
    print(f"Pichi Voice {version}  SHA-256 {digest}  {args.output}")
