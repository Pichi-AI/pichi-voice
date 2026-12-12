#!/usr/bin/env python3
"""List, and on request remove, synthetic preference domains left by older probe runs.

Until 2026-12-10 the probes removed their synthetic domains from inside the run,
which leaves an empty plist in ~/Library/Preferences for every domain (see
Tests/Support/synthetic_preferences.py for why). This script finds those files
by the exact name patterns the probes use and never opens one: sizes and dates
come from the directory entry.

It only lists unless --delete is given. --delete refuses while a regression run
holds the lock and skips files changed within --min-age-hours, because a probe
that is running now may own them; standalone probes do not take that lock.
"""

from __future__ import annotations

import argparse
from collections import defaultdict
import datetime
import importlib.util
import os
from pathlib import Path
import re
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
EMPTY_PLIST_SIZE = 42  # bytes of an empty binary plist, as cfprefsd writes it


def load_helper():
    spec = importlib.util.spec_from_file_location(
        "synthetic_preferences", ROOT / "Tests" / "Support" / "synthetic_preferences.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


helper = load_helper()
UUID = re.compile(helper.UUID_PATTERN)
HASH = re.compile(helper.HASH_PATTERN)


def default_lock() -> Path:
    return Path(os.environ.get("PICHI_REGRESSION_LOCK")
                or Path.home() / "Library" / "Caches" / "pichi-voice-regression.lock")


def shape(name: str) -> str:
    return HASH.sub("<H64>", UUID.sub("<UUID>", name))


def inventory(folder: Path):
    """Returns (owned entries as (name, size, mtime), count of other names that say synthetic)."""
    owned, others = [], 0
    with os.scandir(folder) as entries:
        for entry in entries:
            if not entry.name.endswith(helper.PLIST_SUFFIX):
                continue
            name = entry.name[: -len(helper.PLIST_SUFFIX)]
            if helper.is_owned_name(name):
                info = entry.stat(follow_symlinks=False)
                owned.append((name, info.st_size, info.st_mtime))
            elif "synthetic" in name.lower():
                others += 1
    return sorted(owned), others


def day(timestamp: float) -> str:
    return datetime.datetime.fromtimestamp(timestamp).strftime("%Y-%m-%d")


def report(folder: Path, owned, others: int, now: float, min_age_hours: float) -> list[str]:
    """Prints the inventory and returns the names old enough to remove."""
    groups = defaultdict(list)
    for name, size, mtime in owned:
        groups[shape(name)].append((size, mtime))
    print(f"Synthetic preference files in {folder}:")
    for key in sorted(groups, key=lambda item: (-len(groups[item]), item)):
        rows = groups[key]
        empty = sum(1 for size, _ in rows if size == EMPTY_PLIST_SIZE)
        print(f"  {len(rows):6d}  ({empty} empty)  {day(min(m for _, m in rows))} to "
              f"{day(max(m for _, m in rows))}  {key}")
    limit = now - min_age_hours * 3600
    eligible = [name for name, _, mtime in owned if mtime < limit]
    print(f"Total: {len(owned)} files, {len(eligible)} older than {min_age_hours:g} h.")
    if others:
        print(f"Kept: {others} other names contain 'synthetic' but match no probe pattern.")
    return eligible


def lock_holder(lock: Path):
    """The live process holding the regression lock, 'unknown' if it cannot tell, else None."""
    if not lock.exists():
        return None
    try:
        pid = int((lock / "pid").read_text().strip())
    except (OSError, ValueError):
        return "unknown"
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return None
    except PermissionError:
        return pid
    return pid


def main(argv=None, folder=None, defaults_command=helper.DEFAULTS_COMMAND, now=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--delete", action="store_true", help="remove the listed files that are old enough")
    parser.add_argument("--min-age-hours", type=float, default=1.0,
                        help="only remove files unchanged for this long (default 1)")
    parser.add_argument("--lock", type=Path, default=None, help="regression lock to respect")
    arguments = parser.parse_args(argv)
    if arguments.min_age_hours < 0:
        parser.error("--min-age-hours cannot be negative")
    folder = helper.preferences_folder() if folder is None else Path(folder)
    now = time.time() if now is None else now
    owned, others = inventory(folder)
    eligible = report(folder, owned, others, now, arguments.min_age_hours)
    if not arguments.delete:
        if eligible:
            print("Nothing was removed. Run again with --delete to remove them.")
        return 0
    holder = lock_holder(arguments.lock or default_lock())
    if holder is not None:
        print(f"A regression run holds the lock (process {holder}); nothing was removed.", file=sys.stderr)
        return 2
    removed, refused, left = helper.remove_domains(eligible, folder, defaults_command)
    for name in refused:
        print(f"Refused to remove {name}: not a single regular file", file=sys.stderr)
    for name in left:
        print(f"Not removed: {helper.describe_left(folder, name)}", file=sys.stderr)
    print(f"Removed {len(removed)} of {len(eligible)} files.")
    return 1 if refused or left else 0


if __name__ == "__main__":
    sys.exit(main())
