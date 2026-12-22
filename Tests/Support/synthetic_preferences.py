#!/usr/bin/env python3
"""Run a native probe and remove every synthetic preferences domain it created.

Probes that exercise UserDefaults write real domains to ~/Library/Preferences:
an unbundled executable cannot be pointed at another preferences folder
(CFFIXED_USER_HOME moves NSHomeDirectory, not the files cfprefsd writes).

Removing a domain from inside the probe is not enough. On macOS 26.6 (observed
2026-12-10) removePersistentDomain, removeObject and CFPreferences removal, with
or without synchronize, never delete the plist: cfprefsd keeps the emptied
domain in memory and writes an empty plist 5 to 10 seconds later, usually after
the probe has exited. A file unlinked right after the probe exits comes back.
`defaults delete NAME` and `defaults read NAME` make cfprefsd write its pending
state at once, so after the probe exits this helper empties each owned domain
with `defaults delete`, unlinks the file, and forces a `defaults read` to check
that nothing comes back.

A domain the probe never wrote creates no file, and a written domain is already
on disk when the probe exits, even one it removed just before (2026-12-10: three
probes that set a value, removed the domain and exited at once each left the
written plist at exit, and its empty replacement 15 seconds later), so a folder
scan finds every domain of the run.

The probe owns two kinds of domains:

* names in the unique namespace this helper creates for the run and passes in
  PICHI_SYNTHETIC_PREFERENCES_NAMESPACE (see SyntheticPreferences.swift);
* names it lists, before it first writes them, in the JSON array at
  PICHI_SYNTHETIC_PREFERENCES_MANIFEST. Every listed name must match one of the
  synthetic patterns below, or the manifest is not trusted at all.

`defaults` is used sparingly. Under load cfprefsd keeps a descriptor open for some
of the calls and of the domains it serves. On 2026-12-22 one pass of 5,259 calls
used up all 512, and it then refused the settings of every program on the Mac until
it was restarted. So only domains that have a file are flushed, at most FLUSH_LIMIT
in one pass. A larger pass waits until cfprefsd has written by itself, after which
the unlink alone is enough.

XCTest classes leave the same empty files, under names of their own. For them
--empty-since runs no probe and removes the empty files written since a moment;
scripts/dev/macos.sh regression calls it after its tests.

Usage:

    python3 -S Tests/Support/synthetic_preferences.py \\
        --namespace synthetic-private-settings- -- "$task_test_dir/tests"
    python3 -S Tests/Support/synthetic_preferences.py --empty-since "$run/tests-start"

Around a probe the helper exits with the probe's status, or with 1 when the probe
passed but a domain it owns could not be removed.
"""

from __future__ import annotations

import argparse
from collections import Counter
import json
import os
from pathlib import Path
import plistlib
import pwd
import re
import signal
import stat
import subprocess
import sys
import time
import uuid

NAMESPACE_VARIABLE = "PICHI_SYNTHETIC_PREFERENCES_NAMESPACE"
MANIFEST_VARIABLE = "PICHI_SYNTHETIC_PREFERENCES_MANIFEST"
DEFAULTS_COMMAND = ("defaults",)
DEFAULTS_TIMEOUT_SECONDS = 30
# The most domains one pass flushes through `defaults`, two calls for each.
FLUSH_LIMIT = 20
# cfprefsd holds an emptied domain back for 5 to 10 seconds. On 2026-12-22, at a load average
# above 130, files unlinked 1 and 4 seconds after their process ended came back; files unlinked
# after 8, 12 and 16 seconds did not (12 domains each).
SETTLE_SECONDS = 15

UUID_PATTERN = r"[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}"
HASH_PATTERN = r"[0-9a-f]{64}"

# A probe that takes a namespace starts it with one of these prefixes. They are
# also the prefixes older runs used, so the one-time cleanup recognises those.
NAMESPACE_BASES = (
    "synthetic-private-settings-",
    "synthetic-sensitive-policy-",
    "synthetic.context-profile.",
    "account.synthetic.",
    "sensitive-dictionary-synthetic-",
    "SyntheticAudioScopePolicy.",
    "synthetic.profile-stores.",
)

OWNED_PATTERNS = (
    "(?:" + "|".join(re.escape(base) for base in NAMESPACE_BASES) + ")"
    + UUID_PATTERN + r"(?:\.[A-Za-z0-9_-]+)*",
    r"synthetic\.file-operation\." + UUID_PATTERN,
    # Probes that compile the real AppBrand run unbundled, so their private
    # profiles live under this namespace. The installed app never uses it.
    r"local\.voice\.unbundled\.private-profile\." + HASH_PATTERN,
)
OWNED = re.compile("|".join("(?:" + pattern + ")" for pattern in OWNED_PATTERNS))

# A name made for one use holds a UUID or a SHA-256.
UUID = re.compile(UUID_PATTERN, re.IGNORECASE)
HASH = re.compile(HASH_PATTERN)
# Never touched by --empty-since: other vendors' domains, the app under any identity but that of
# the regression tests, and the profiles of unbundled builds, which the probes above remove.
NOT_FROM_XCTEST = re.compile(r"(?:com|org|net|io)\.|ai\.pichi\.voice\.(?!regression\.)|local\.voice\.unbundled\.")
# Inherited tests in DictationE2ETests.swift never clear these suites, so their files hold values.
NEVER_CLEARED = re.compile(r"AutomaticDictionarySuggestionPolicyTests\." + UUID_PATTERN)

PLIST_SUFFIX = ".plist"
EMPTY_PLIST = plistlib.dumps({}, fmt=plistlib.FMT_BINARY)  # byte for byte what cfprefsd writes


class CleanupError(Exception):
    """A domain could not be removed safely."""


class Interrupted(Exception):
    """The helper received a signal while the probe was running."""

    def __init__(self, signum: int):
        super().__init__(signum)
        self.signum = signum


def preferences_folder() -> Path:
    """The real per-user preferences folder, which cfprefsd uses whatever HOME says."""
    return Path(pwd.getpwuid(os.getuid()).pw_dir) / "Library" / "Preferences"


def is_owned_name(name: str) -> bool:
    return OWNED.fullmatch(name) is not None


def new_namespace(base: str) -> str:
    if base not in NAMESPACE_BASES:
        raise ValueError(f"unknown namespace base {base!r}")
    return base + str(uuid.uuid4()).upper()


def namespace_domains(folder: Path, namespace: str) -> list[str]:
    """Domains of one run: the namespace itself and every name below it."""
    names = []
    for entry in os.listdir(folder):
        if entry.endswith(PLIST_SUFFIX):
            name = entry[: -len(PLIST_SUFFIX)]
            if name == namespace or name.startswith(namespace + "."):
                names.append(name)
    return sorted(names)


def manifest_domains(manifest: Path) -> list[str]:
    """Names the probe listed; refuses the whole list if any name is not synthetic."""
    try:
        text = manifest.read_text()
    except FileNotFoundError:
        return []
    try:
        names = json.loads(text)
    except ValueError as error:
        raise CleanupError(f"{manifest} is not valid JSON: {error}") from None
    if not isinstance(names, list) or not all(isinstance(name, str) for name in names):
        raise CleanupError(f"{manifest} is not a JSON array of domain names")
    foreign = [name for name in names if not is_owned_name(name)]
    if foreign:
        raise CleanupError(f"{manifest} lists names outside the synthetic patterns: {', '.join(foreign)}")
    return names


def run_defaults(defaults_command, verb: str, name: str) -> bool:
    """Runs `defaults VERB NAME`. False when it could not start or did not finish in time."""
    # The status is ignored: both verbs fail for a domain that no longer exists,
    # which is the outcome this helper wants. Output is discarded, not read.
    try:
        subprocess.run([*defaults_command, verb, name], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                       stderr=subprocess.DEVNULL, check=False, timeout=DEFAULTS_TIMEOUT_SECONDS)
    except (OSError, subprocess.SubprocessError) as error:
        print(f"synthetic_preferences: could not run defaults {verb} {name}: {error}", file=sys.stderr)
        return False
    return True


def single_file(path: Path):
    """True for a regular file with one link, False for anything else, None when absent."""
    try:
        info = path.lstat()
    except FileNotFoundError:
        return None
    return stat.S_ISREG(info.st_mode) and info.st_nlink == 1


def remove_domains(names, folder: Path, defaults_command=DEFAULTS_COMMAND, settled=False):
    """Empty, unlink and verify each domain that has a file. Returns (removed, refused, left) name lists.

    `settled` says that every file is older than SETTLE_SECONDS, so cfprefsd holds nothing back for it."""
    present, removed, refused = [], [], []
    for name in dict.fromkeys(names):
        state = single_file(folder / (name + PLIST_SUFFIX))
        # A link would make `defaults` or the unlink reach a file outside this domain.
        if not is_owned_name(name) or state is False:
            refused.append(name)
        elif state:
            present.append(name)
    flush = not settled and len(present) <= FLUSH_LIMIT
    if not settled and not flush:
        time.sleep(SETTLE_SECONDS)
    for name in present:
        path = folder / (name + PLIST_SUFFIX)
        if flush:
            # Makes cfprefsd write the emptied domain now instead of after the unlink.
            run_defaults(defaults_command, "delete", name)
        state = single_file(path)
        if state is False:
            refused.append(name)
        elif state:
            try:
                path.unlink()
            except OSError as error:
                # The read-back below finds the file and reports the domain as left.
                print(f"synthetic_preferences: could not remove {path}: {error}", file=sys.stderr)
            else:
                removed.append(name)
    left = []
    for name in present:
        if name in refused:
            continue
        # A write cfprefsd still held for this domain would land now. Without that
        # read nothing shows the domain is gone, so it counts as left.
        checked = not flush or run_defaults(defaults_command, "read", name)
        if not checked or os.path.lexists(folder / (name + PLIST_SUFFIX)):
            left.append(name)
    return [name for name in removed if name not in left], refused, left


def is_empty(path: Path) -> bool:
    """Whether the file is the empty plist. A file of any other size is not opened."""
    try:
        return path.lstat().st_size == len(EMPTY_PLIST) and path.read_bytes() == EMPTY_PLIST
    except OSError:
        return False


def one_use_names(folder: Path, since: int) -> list[str]:
    """Domains with a name made for one use whose file was written at `since` (nanoseconds) or later."""
    names = []
    for entry in os.listdir(folder):
        name = entry[: -len(PLIST_SUFFIX)]
        if (not entry.endswith(PLIST_SUFFIX) or NOT_FROM_XCTEST.match(name)
                or not (UUID.search(name) or HASH.search(name))):
            continue
        try:
            info = (folder / entry).lstat()
        except FileNotFoundError:
            continue  # another cleanup was faster
        if stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and info.st_mtime_ns >= since:
            names.append(name)
    return sorted(names)


def shape(name: str) -> str:
    return HASH.sub("<H64>", UUID.sub("<UUID>", name))


def remove_empty_since(marker: Path, folder: Path) -> str:
    """Removes the empty files tests left since the marker was written. Returns a line for the log.

    The names do not tell which process made a file, but an empty one needs no owner: every process reads it
    as it reads a missing file, and cfprefsd writes it anew when a running process stores a value. Files that
    hold values stay and are reported by shape, except those of the tests in NEVER_CLEARED."""
    since = marker.stat().st_mtime_ns

    def may_go(name):
        return NEVER_CLEARED.fullmatch(name) or is_empty(folder / (name + PLIST_SUFFIX))

    names = one_use_names(folder, since)
    deadline = time.monotonic() + SETTLE_SECONDS
    # A suite cleared at the end of the last test still has its values on disk for a few seconds.
    while not all(map(may_go, names)) and time.monotonic() < deadline:
        time.sleep(1)
        names = one_use_names(folder, since)
    removed, kept = 0, []
    for name in names:
        path = folder / (name + PLIST_SUFFIX)
        try:
            # Asked again right before the removal: a test that still runs may have stored values meanwhile.
            if may_go(name):
                path.unlink()
                removed += 1
            elif path.exists():
                kept.append(name)
        except FileNotFoundError:
            pass  # another cleanup was faster
    shapes = ", ".join(f"{count} {key}" for key, count in Counter(map(shape, kept)).most_common(5))
    return (f"Preference files written during the tests: removed {removed}, "
            f"kept {len(kept)} that hold values" + (f" ({shapes})." if kept else "."))


def describe_left(folder: Path, name: str) -> str:
    """Why remove_domains counts a domain as left."""
    if os.path.lexists(folder / (name + PLIST_SUFFIX)):
        return f"{name}{PLIST_SUFFIX} is still in {folder} after removal"
    return f"{name} could not be checked: defaults did not read it back"


def cleanup(folder: Path, namespace=None, manifest=None, defaults_command=DEFAULTS_COMMAND) -> list[str]:
    """Removes the run's domains and returns the problems it found."""
    problems = []
    names = []
    if namespace is not None:
        names += namespace_domains(folder, namespace)
    if manifest is not None:
        try:
            names += manifest_domains(manifest)
        except CleanupError as error:
            problems.append(str(error))
    removed, refused, left = remove_domains(names, folder, defaults_command)
    problems += [f"refused to remove {name}: "
                 + ("not a single regular file" if is_owned_name(name) else "not a synthetic domain name")
                 for name in refused]
    problems += [describe_left(folder, name) for name in left]
    print(f"synthetic_preferences: checked {len(set(names))} domain(s), removed {len(removed)} file(s), "
          f"{len(problems)} problem(s)", file=sys.stderr)
    return problems


def run(command, namespace_base=None, manifest=None, timeout=None, folder=None,
        defaults_command=DEFAULTS_COMMAND, environment=None) -> int:
    """Runs the probe, then removes its domains also after a failure, timeout or signal."""
    folder = preferences_folder() if folder is None else Path(folder)
    environment = dict(os.environ if environment is None else environment)
    namespace = None
    if namespace_base is not None:
        namespace = new_namespace(namespace_base)
        environment[NAMESPACE_VARIABLE] = namespace
    if manifest is not None:
        manifest = Path(manifest)
        # Only names written by this run are trusted.
        if manifest.exists() or manifest.is_symlink():
            manifest.unlink()
        environment[MANIFEST_VARIABLE] = str(manifest)

    def interrupt(signum, _frame):
        raise Interrupted(signum)

    watched = (signal.SIGTERM, signal.SIGHUP, signal.SIGINT)
    previous = {signum: signal.signal(signum, interrupt) for signum in watched}
    child = None
    status = 1
    try:
        child = subprocess.Popen(command, env=environment)
        try:
            status = child.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            print(f"synthetic_preferences: {command[0]} ran longer than {timeout} s", file=sys.stderr)
            child.kill()
            child.wait()
            status = 124
    except Interrupted as interruption:
        status = 128 + interruption.signum
    finally:
        for signum in watched:
            signal.signal(signum, signal.SIG_IGN)
        try:
            if child is not None and child.poll() is None:
                # The probe shares the process group, so it normally received the
                # same signal. Give it a moment to exit before it is killed.
                try:
                    child.wait(timeout=1)
                except subprocess.TimeoutExpired:
                    child.kill()
                    child.wait()
            try:
                problems = cleanup(folder, namespace, manifest, defaults_command)
            except Exception as error:  # report it without hiding the probe's status
                problems = [f"cleanup stopped early: {error!r}"]
        finally:
            for signum, handler in previous.items():
                signal.signal(signum, handler)
    for problem in problems:
        print(f"synthetic_preferences: {problem}", file=sys.stderr)
    if status < 0:
        # Popen reports a probe killed by a signal as minus its number; shells use 128 + n.
        status = 128 - status
    if status != 0:
        return status
    return 1 if problems else 0


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(
        description="Run a probe and remove the preference domains it created, also when it fails.")
    parser.add_argument("--namespace", choices=NAMESPACE_BASES,
                        help="give the probe a unique namespace that starts with this prefix")
    parser.add_argument("--manifest", type=Path,
                        help="JSON array where the probe lists other domains before it writes them")
    parser.add_argument("--timeout", type=float, help="stop the probe after this many seconds")
    parser.add_argument("--empty-since", type=Path, metavar="FILE",
                        help="run no probe; remove the empty files tests left since FILE was written")
    parser.add_argument("--folder", type=Path, help="with --empty-since: another preferences folder")
    parser.add_argument("command", nargs=argparse.REMAINDER, help="the probe command, after --")
    arguments = parser.parse_args(argv)
    command = arguments.command[1:] if arguments.command[:1] == ["--"] else arguments.command
    if arguments.empty_since is not None:
        if command or arguments.namespace or arguments.manifest:
            parser.error("--empty-since runs no probe")
        print(remove_empty_since(arguments.empty_since, arguments.folder or preferences_folder()))
        return 0
    if arguments.folder is not None:
        parser.error("--folder goes with --empty-since")
    if not command:
        parser.error("give the probe command after --")
    if arguments.namespace is None and arguments.manifest is None:
        parser.error("give --namespace, --manifest or both")
    return run(command, arguments.namespace, arguments.manifest, arguments.timeout)


if __name__ == "__main__":
    sys.exit(main())
