#!/usr/bin/env python3
"""Compose or check the direct-calendar inputs of a Pichi Voice Mac build."""
import argparse
import os
from pathlib import Path
import plistlib
import re
import sys
import tempfile


GOOGLE = "PICHI_CALENDAR_GOOGLE_ID"
SCHEME = "PICHI_CALENDAR_GOOGLE_SCHEME"
OUTLOOK = "PICHI_CALENDAR_OUTLOOK_ID"
YANDEX = "PICHI_CALENDAR_YANDEX_ID"
CLIENTS = {GOOGLE: "google", OUTLOOK: "outlook", YANDEX: "yandex"}
PATTERNS = {
    GOOGLE: r"[0-9]+-[a-z0-9]+\.apps\.googleusercontent\.com",
    OUTLOOK: r"[a-fA-F0-9]{8}(?:-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12}",
    YANDEX: r"[a-f0-9]{32}",
}


def registrations(path):
    """Read public native identifiers only. Never forward arbitrary Xcode directives."""
    values = {}
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("//"):
            continue
        key, _, value = (item.strip() for item in line.partition("="))
        if key not in (*CLIENTS, SCHEME) or key in values:
            raise ValueError("Unknown or repeated calendar setting")
        values[key] = value
    if not values.keys() & CLIENTS.keys():
        raise ValueError("No calendar registrations")
    for key, pattern in PATTERNS.items():
        if key in values and (len(values[key]) > 200 or not re.fullmatch(pattern, values[key])):
            raise ValueError("Invalid calendar identifier")
    if values.get(OUTLOOK) == "00000000-0000-0000-0000-000000000000":
        raise ValueError("Empty Outlook registration")
    if GOOGLE in values:
        expected = ".".join(reversed(values[GOOGLE].split(".")))
        if values.get(SCHEME, expected) != expected:
            raise ValueError("Mismatched Google callback")
        values[SCHEME] = expected
    elif SCHEME in values:
        raise ValueError("Google callback without a registered client")
    return values


def prepare(values, output, analytics):
    """Replace only the owned build input, separate from the registrations."""
    output.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    include = ""
    if analytics:
        if not (output.parent / "pichi-posthog.xcconfig").is_file():
            raise ValueError("Prepare the analytics configuration first")
        include = '#include "pichi-posthog.xcconfig"\n'
    config = include + "".join(f"{key} = {value}\n" for key, value in values.items())
    with tempfile.NamedTemporaryFile(dir=output.parent, mode="w", encoding="utf-8", delete=False) as temporary:
        path = Path(temporary.name)
        try:
            temporary.write(config)
            temporary.flush()
            os.replace(path, output)
        finally:
            path.unlink(missing_ok=True)


def verify(values, info):
    if info.get("CFBundleIdentifier") != "ai.pichi.voice":
        raise ValueError("This check is for the Pichi Voice Mac distribution")
    types = info.get("CFBundleURLTypes")
    if not isinstance(types, list):
        raise ValueError("Missing URL schemes")
    schemes = set()
    for entry in types:
        group = entry.get("CFBundleURLSchemes") if isinstance(entry, dict) else None
        if not isinstance(group, list) or not all(isinstance(s, str) for s in group):
            raise ValueError("Invalid URL scheme list")
        schemes.update(group)
    callbacks = {GOOGLE: values.get(SCHEME), OUTLOOK: "msauth.ai.pichi.voice", YANDEX: "ai.pichi.voice"}
    for key, provider in CLIENTS.items():
        if info.get("PichiCalendar." + provider, "") != values.get(key, ""):
            raise ValueError("Unexpected or missing client for " + provider)
        if key in values and callbacks[key] not in schemes:
            raise ValueError("Missing callback for " + provider)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--registrations", required=True, type=Path)
    action = parser.add_mutually_exclusive_group(required=True)
    action.add_argument("--prepare", action="store_true")
    action.add_argument("--verify", type=Path, metavar="APP")
    parser.add_argument("--with-analytics", action="store_true")
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[2]
    output = root / ".build/private/pichi-native-calendars.xcconfig"
    try:
        if args.prepare:
            if output.parent.resolve() != output.parent or output.is_symlink():
                raise ValueError("Build input must stay inside this checkout")
            if args.registrations.resolve() == output.resolve():
                raise ValueError("Use a separate approved registration file")
            # A failed refresh must not silently reuse yesterday's clients.
            output.unlink(missing_ok=True)
        values = registrations(args.registrations)
        if args.prepare:
            prepare(values, output, args.with_analytics)
            print("Prepared .build/private/pichi-native-calendars.xcconfig")
        else:
            if args.with_analytics:
                parser.error("--with-analytics is a preparation option")
            verify(values, plistlib.loads((args.verify / "Contents/Info.plist").read_bytes()))
            print("Verified calendar clients and callbacks:", ", ".join(v for k, v in CLIENTS.items() if k in values))
    except (OSError, ValueError, plistlib.InvalidFileException, AttributeError, TypeError):
        # Neither identifiers nor build settings belong in CI or shell output.
        print("Calendar input or bundle mismatch. Check the registration file, client IDs and return schemes.", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
