#!/usr/bin/env python3
"""Exercise the synthetic preferences helper and both cleanups in a temporary folder.

A fake `defaults` stands in for cfprefsd: a domain the probe removed stays pending and
its empty plist lands later, unless `defaults delete` or `defaults read` flushes it.
No test touches the real preferences folder.
"""

import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import plistlib
import signal
import subprocess
import sys
import tempfile
import time
import types
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


helper = load("synthetic_preferences", ROOT / "Tests/Support/synthetic_preferences.py")
cleaner = load("clean_synthetic_preferences", ROOT / "scripts/dev/clean-synthetic-preferences.py")

EMPTY = plistlib.dumps({}, fmt=plistlib.FMT_BINARY)  # what cfprefsd writes for an emptied domain
UUID_A = "3BCF135F-B7AC-4FA2-9FF0-516F5D04DC95"
UUID_B = "8E1A7C42-1D55-4E7A-A1F4-0C2B9B6D7E10"
HASH_A = "a" * 64
HASH_B = "0123456789abcdef" * 4

# Simulates cfprefsd for one folder and logs each call. With mode "all" both verbs
# write a pending empty plist at once, as on macOS. Mode "read" models a delete that
# does not flush, so the pending write lands after the unlink. Mode "hang" never answers.
FAKE_DEFAULTS = r'''
import json, os, sys, time
folder, pending_path, mode, empty, verb, name = sys.argv[1:7]
with open(pending_path) as handle:
    pending = json.load(handle)
with open(pending_path + ".calls", "a") as handle:
    handle.write(verb + " " + name + "\n")
if mode == "hang":
    time.sleep(30)
path = os.path.join(folder, name + ".plist")
existed = os.path.lexists(path) or name in pending

def write_empty():
    # cfprefsd replaces the file, so a write never goes through a link.
    with open(path + ".tmp", "wb") as handle:
        handle.write(bytes.fromhex(empty))
    os.replace(path + ".tmp", path)

if name in pending and (mode == "all" or verb == "read"):
    write_empty()
    pending.remove(name)
    with open(pending_path, "w") as handle:
        json.dump(pending, handle)
elif verb == "delete" and existed:
    write_empty()
sys.exit(0 if existed else 1)
'''

# Acts like a probe that removed its domains in process: the content is on disk and
# an empty plist is still pending for each domain.
FAKE_PROBE = r'''
import json, os, sys, time
folder, pending_path, spec = sys.argv[1], sys.argv[2], json.loads(sys.argv[3])
namespace = os.environ.get("PICHI_SYNTHETIC_PREFERENCES_NAMESPACE")
manifest = os.environ.get("PICHI_SYNTHETIC_PREFERENCES_MANIFEST")
if spec.get("report"):
    with open(spec["report"], "w") as handle:
        json.dump({"namespace": namespace, "manifest": manifest}, handle)
names = [namespace + "." + suffix for suffix in spec.get("suffixes", [])]
if "listed" in spec:
    with open(manifest, "w") as handle:
        json.dump(spec["listed"], handle)
    names += spec.get("write_listed", spec["listed"])
with open(pending_path) as handle:
    pending = json.load(handle)
for name in names:
    path = os.path.join(folder, name + ".plist")
    if name in spec.get("symlink", {}):
        os.symlink(spec["symlink"][name], path)
    elif name in spec.get("hardlink", {}):
        os.link(spec["hardlink"][name], path)
    else:
        with open(path, "wb") as handle:
            handle.write(b"bplist00 synthetic value")
        pending.append(name)
with open(pending_path, "w") as handle:
    json.dump(pending, handle)
if spec.get("ready"):
    open(spec["ready"], "w").close()
time.sleep(spec.get("sleep", 0))
if spec.get("signal"):
    os.kill(os.getpid(), spec["signal"])
sys.exit(spec.get("exit", 0))
'''

# Runs the helper in its own process group, as the probe runners do.
DRIVER = r'''
import importlib.util, json, sys
spec = importlib.util.spec_from_file_location("synthetic_preferences", sys.argv[1])
helper = importlib.util.module_from_spec(spec)
spec.loader.exec_module(helper)
options = json.loads(sys.argv[2])
sys.exit(helper.run(options["command"], namespace_base=options["base"], folder=options["folder"],
                    defaults_command=options["defaults"]))
'''


class Sandbox:
    def __init__(self, root: Path):
        self.root = root
        self.folder = root / "Preferences"
        self.folder.mkdir()
        self.pending = root / "pending.json"
        self.pending.write_text("[]")
        self.fake_defaults = root / "fake_defaults.py"
        self.fake_defaults.write_text(FAKE_DEFAULTS)
        self.fake_probe = root / "fake_probe.py"
        self.fake_probe.write_text(FAKE_PROBE)

    def defaults(self, mode="all"):
        return [sys.executable, "-S", str(self.fake_defaults), str(self.folder), str(self.pending), mode, EMPTY.hex()]

    def probe(self, **spec):
        return [sys.executable, "-S", str(self.fake_probe), str(self.folder), str(self.pending), json.dumps(spec)]

    def write(self, name, data=b"user value"):
        path = self.folder / (name + ".plist")
        path.write_bytes(data)
        return path

    def settle(self):
        """cfprefsd writes every domain it still holds, as it does seconds after the probe exits."""
        for name in json.loads(self.pending.read_text()):
            (self.folder / (name + ".plist")).write_bytes(EMPTY)
        self.pending.write_text("[]")

    def names(self):
        return sorted(path.name for path in self.folder.iterdir())

    def calls(self):
        path = Path(str(self.pending) + ".calls")
        return path.read_text().splitlines() if path.exists() else []


class FakeClock:
    """Stands in for the time module of the helper: a wait costs nothing and runs what macOS does meanwhile."""

    def __init__(self, during_wait=lambda: None):
        self.now, self.waits, self.during_wait = 0.0, [], during_wait
        self.module = types.SimpleNamespace(sleep=self.sleep, monotonic=lambda: self.now)

    def sleep(self, seconds):
        self.now += seconds
        self.waits.append(seconds)
        self.during_wait()


class SandboxTestCase(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="synthetic-preferences-")
        self.addCleanup(temporary.cleanup)
        self.box = Sandbox(Path(temporary.name))

    def run_helper(self, command, base="synthetic-private-settings-", manifest=None, timeout=None, mode="all"):
        stderr = io.StringIO()
        with contextlib.redirect_stderr(stderr):
            status = helper.run(command, namespace_base=base, manifest=manifest, timeout=timeout,
                                folder=self.box.folder, defaults_command=self.box.defaults(mode))
        return status, stderr.getvalue()


class NamePatternTests(unittest.TestCase):
    def test_the_empty_plist_is_the_one_cfprefsd_writes(self):
        # Read from ~/Library/Preferences on macOS 26.6 after a test removed its domain.
        written = "62706c6973743030d0080000000000000101000000000000000100000000000000000000000000000009"
        self.assertEqual(helper.EMPTY_PLIST.hex(), written)
        self.assertEqual(EMPTY, helper.EMPTY_PLIST)

    def test_every_probe_shape_is_owned(self):
        for name in (
                f"synthetic-private-settings-{UUID_A}.private-profile.{HASH_A}",
                f"synthetic-private-settings-{UUID_A}.synthetic-guest",
                f"synthetic-sensitive-policy-{UUID_A}.private-profile.{HASH_B}",
                f"synthetic.context-profile.{UUID_A}.legacy-harness",
                f"synthetic.context-profile.{UUID_A}.private-profile.{HASH_A}",
                f"synthetic.context-profile.{UUID_A}.edit-mode-consent-{UUID_B}-A",
                f"account.synthetic.{UUID_A}",
                f"account.synthetic.{UUID_A}.{UUID_B}",
                f"sensitive-dictionary-synthetic-{UUID_A}",
                f"sensitive-dictionary-synthetic-{UUID_A}.persistence",
                f"SyntheticAudioScopePolicy.{UUID_A}",
                f"SyntheticAudioScopePolicy.{UUID_A}.policy",
                f"SyntheticAudioScopePolicy.{UUID_A}.policy_suite",
                f"synthetic.profile-stores.{UUID_A}",
                f"synthetic.profile-stores.{UUID_A}.{UUID_B}",
                f"synthetic.file-operation.{UUID_A}",
                f"local.voice.unbundled.private-profile.{HASH_A}"):
            with self.subTest(name=name):
                self.assertTrue(helper.is_owned_name(name))

    def test_real_and_unattributed_domains_are_not_owned(self):
        for name in (
                "com.apple.finder", "ai.pichi.voice", f"ai.pichi.voice.private-profile.{HASH_A}",
                "local.voice.unbundled", f"local.voice.unbundled.private-profile.{HASH_A[:63]}",
                f"synthetic-private-settings-{UUID_A.lower()}", f"SyntheticStreamingPreference.{UUID_A}",
                f"pichi-beta2-ai-synthetic-{UUID_A}", f"synthetic.file-operation.{UUID_A}.extra",
                # Plain consent suites from runs before the namespace and from XCTest.
                f"EditModeConsent-{UUID_A}-A",
                f"account.synthetic.{UUID_A}/../com.apple.finder", f"account.synthetic.{UUID_A}..x",
                f"x.account.synthetic.{UUID_A}", "synthetic-private-settings-"):
            with self.subTest(name=name):
                self.assertFalse(helper.is_owned_name(name))

    def test_namespace_must_use_a_known_base(self):
        namespace = helper.new_namespace("account.synthetic.")
        self.assertRegex(namespace, r"^account\.synthetic\." + helper.UUID_PATTERN + "$")
        self.assertNotEqual(namespace, helper.new_namespace("account.synthetic."))
        with self.assertRaises(ValueError):
            helper.new_namespace("com.apple.")

    def test_namespace_scan_takes_only_the_namespace_and_names_below_it(self):
        with tempfile.TemporaryDirectory() as name:
            folder = Path(name)
            namespace = f"account.synthetic.{UUID_A}"
            for entry in (namespace, namespace + ".one", namespace + "X", f"account.synthetic.{UUID_B}.one"):
                (folder / (entry + ".plist")).write_bytes(b"x")
            (folder / (namespace + ".two.lockfile")).write_bytes(b"x")
            self.assertEqual(helper.namespace_domains(folder, namespace), [namespace, namespace + ".one"])


class RunTests(SandboxTestCase):
    def test_namespace_domains_are_removed_and_stay_removed(self):
        report = self.box.root / "report.json"
        user = self.box.write("com.apple.finder")
        other_run = self.box.write(f"synthetic-private-settings-{UUID_B}.private-profile.{HASH_A}", EMPTY)
        status, stderr = self.run_helper(self.box.probe(
            suffixes=[f"private-profile.{HASH_A}", f"private-profile.{HASH_B}", "synthetic-guest"],
            report=str(report)))
        self.assertEqual(status, 0, stderr)
        self.assertIn("checked 3 domain(s), removed 3 file(s), 0 problem(s)", stderr)
        self.assertRegex(json.loads(report.read_text())["namespace"],
                         r"^synthetic-private-settings-" + helper.UUID_PATTERN + "$")
        self.box.settle()
        self.assertEqual(self.box.names(), sorted([user.name, other_run.name]))
        self.assertEqual(user.read_bytes(), b"user value")
        # Each domain is emptied before the unlink and read back after it.
        calls = self.box.calls()
        self.assertEqual([call.split()[0] for call in calls], ["delete"] * 3 + ["read"] * 3)
        self.assertFalse(any("com.apple.finder" in call or UUID_B in call for call in calls))

    def test_manifest_domains_are_removed(self):
        manifest = self.box.root / "owned-domains.json"
        manifest.write_text(json.dumps(["com.apple.finder"]))  # a stale manifest is never trusted
        user = self.box.write("com.apple.finder")
        listed = [f"synthetic.file-operation.{UUID_A}", f"local.voice.unbundled.private-profile.{HASH_A}",
                  f"synthetic.file-operation.{UUID_B}"]
        status, stderr = self.run_helper(self.box.probe(listed=listed, write_listed=listed[:2]),
                                         base=None, manifest=manifest)
        self.assertEqual(status, 0, stderr)
        # A listed domain the probe never wrote has no file, so it costs no `defaults` call.
        self.assertIn("checked 3 domain(s), removed 2 file(s), 0 problem(s)", stderr)
        self.assertEqual(self.box.calls(), [f"{verb} {name}" for verb in ("delete", "read") for name in listed[:2]])
        self.box.settle()
        self.assertEqual(self.box.names(), [user.name])
        self.assertEqual(user.read_bytes(), b"user value")

    def test_many_domains_wait_for_cfprefsd_instead_of_flushing_it(self):
        for count, calls, waits in ((2, 4, []), (3, 0, [helper.SETTLE_SECONDS])):
            with self.subTest(domains=count):
                box = Sandbox(Path(tempfile.mkdtemp(dir=self.box.root)))
                clock = FakeClock(box.settle)
                with mock.patch.object(helper, "FLUSH_LIMIT", 2), mock.patch.object(helper, "time", clock.module), \
                        contextlib.redirect_stderr(io.StringIO()) as stderr:
                    status = helper.run(box.probe(suffixes=[f"suite-{index}" for index in range(count)]),
                                        namespace_base="account.synthetic.", folder=box.folder,
                                        defaults_command=box.defaults())
                self.assertEqual(status, 0, stderr.getvalue())
                self.assertIn(f"removed {count} file(s), 0 problem(s)", stderr.getvalue())
                self.assertEqual((len(box.calls()), clock.waits), (calls, waits))
                box.settle()
                self.assertEqual(box.names(), [])

    def test_a_failing_probe_is_cleaned_and_keeps_its_status(self):
        status, stderr = self.run_helper(self.box.probe(suffixes=["legacy-harness"], exit=3),
                                         base="synthetic.context-profile.")
        self.assertEqual(status, 3, stderr)
        self.box.settle()
        self.assertEqual(self.box.names(), [])

    def test_a_probe_that_runs_too_long_is_stopped_and_cleaned(self):
        started = time.monotonic()
        status, stderr = self.run_helper(self.box.probe(suffixes=["policy"], sleep=30),
                                         base="SyntheticAudioScopePolicy.", timeout=1)
        self.assertEqual(status, 124, stderr)
        self.assertLess(time.monotonic() - started, 20)
        self.assertIn("ran longer than 1", stderr)
        self.box.settle()
        self.assertEqual(self.box.names(), [])

    def test_a_manifest_with_a_foreign_name_is_not_trusted(self):
        manifest = self.box.root / "owned-domains.json"
        user = self.box.write("com.apple.finder")
        listed = [f"synthetic.profile-stores.{UUID_A}", "com.apple.finder"]
        status, stderr = self.run_helper(self.box.probe(listed=listed, write_listed=[], suffixes=[UUID_B]),
                                         base="synthetic.profile-stores.", manifest=manifest)
        self.assertEqual(status, 1)
        self.assertIn("outside the synthetic patterns: com.apple.finder", stderr)
        self.box.settle()
        # The namespace is still cleaned; the user's file is neither emptied nor removed.
        self.assertEqual(self.box.names(), [user.name])
        self.assertEqual(user.read_bytes(), b"user value")
        self.assertFalse(any("com.apple.finder" in call for call in self.box.calls()))

    def test_links_are_never_followed_or_removed(self):
        target = self.box.root / "target.plist"
        target.write_bytes(b"outside value")
        namespace = f"synthetic-private-settings-{UUID_A}"
        with mock.patch.object(helper, "new_namespace", return_value=namespace):
            status, stderr = self.run_helper(self.box.probe(
                suffixes=["symlinked", "hardlinked", "plain"],
                symlink={namespace + ".symlinked": str(target)}, hardlink={namespace + ".hardlinked": str(target)}))
        self.assertEqual(status, 1)
        self.assertIn(f"refused to remove {namespace}.symlinked", stderr)
        self.assertIn(f"refused to remove {namespace}.hardlinked", stderr)
        self.box.settle()
        self.assertEqual(self.box.names(), [namespace + ".hardlinked.plist", namespace + ".symlinked.plist"])
        self.assertEqual(target.read_bytes(), b"outside value")
        self.assertEqual(self.box.calls(), [f"delete {namespace}.plain", f"read {namespace}.plain"])

    def test_a_namespace_name_outside_the_patterns_is_left_alone(self):
        namespace = f"account.synthetic.{UUID_A}"
        with mock.patch.object(helper, "new_namespace", return_value=namespace):
            status, stderr = self.run_helper(self.box.probe(suffixes=["odd name", "plain"]), base="account.synthetic.")
        self.assertEqual(status, 1)
        self.assertIn(f"refused to remove {namespace}.odd name: not a synthetic domain name", stderr)
        self.assertEqual(self.box.calls(), [f"delete {namespace}.plain", f"read {namespace}.plain"])

    def test_a_domain_that_comes_back_is_reported(self):
        # Negative control: when `defaults delete` does not flush the pending write, the
        # unlink loses the race, the file comes back, and the run must fail.
        status, stderr = self.run_helper(self.box.probe(suffixes=["persistence"]),
                                         base="sensitive-dictionary-synthetic-", mode="read")
        self.assertEqual(status, 1)
        self.assertRegex(stderr, r"sensitive-dictionary-synthetic-" + helper.UUID_PATTERN
                         + r"\.persistence\.plist is still in ")

    def test_a_hanging_defaults_is_cut_short_and_every_domain_is_still_tried(self):
        started = time.monotonic()
        with mock.patch.object(helper, "DEFAULTS_TIMEOUT_SECONDS", 0.5):
            status, stderr = self.run_helper(self.box.probe(suffixes=["one", "two"], exit=3),
                                             base="account.synthetic.", mode="hang")
        self.assertEqual(status, 3, stderr)  # the probe's own status, not the cleanup's
        self.assertLess(time.monotonic() - started, 15)
        self.assertEqual([call.split()[0] for call in self.box.calls()], ["delete", "delete", "read", "read"])
        self.assertEqual(stderr.count("could not run defaults"), 4)
        # Nothing read the domains back, so neither counts as removed: cfprefsd may still write them.
        self.assertIn("checked 2 domain(s), removed 0 file(s), 2 problem(s)", stderr)
        self.assertEqual(stderr.count("could not be checked: defaults did not read it back"), 2)
        self.box.settle()
        self.assertEqual(len(self.box.names()), 2)

    def test_a_missing_defaults_fails_a_passing_probe(self):
        stderr = io.StringIO()
        with contextlib.redirect_stderr(stderr):
            status = helper.run(self.box.probe(suffixes=["one"]), namespace_base="account.synthetic.",
                                folder=self.box.folder, defaults_command=[str(self.box.root / "no-such-defaults")])
        self.assertEqual(status, 1, stderr.getvalue())
        self.assertEqual(stderr.getvalue().count("could not run defaults"), 2)
        self.assertIn("removed 0 file(s), 1 problem(s)", stderr.getvalue())

    def test_an_unexpected_cleanup_error_keeps_the_probe_status(self):
        for exit_status, expected in ((3, 3), (0, 1)):
            with self.subTest(exit=exit_status), \
                    mock.patch.object(helper, "cleanup", side_effect=RuntimeError("boom")):
                status, stderr = self.run_helper(self.box.probe(suffixes=["one"], exit=exit_status),
                                                 base="account.synthetic.")
                self.assertEqual(status, expected, stderr)
                self.assertIn("cleanup stopped early: RuntimeError('boom')", stderr)

    def test_a_probe_killed_by_a_signal_reports_128_plus_its_number(self):
        status, stderr = self.run_helper(self.box.probe(suffixes=["one"], signal=int(signal.SIGKILL)),
                                         base="account.synthetic.")
        self.assertEqual(status, 128 + signal.SIGKILL, stderr)
        self.assertIn("checked 1 domain(s), removed 1 file(s), 0 problem(s)", stderr)

    def test_a_termination_signal_still_cleans(self):
        ready = self.box.root / "ready"
        driver = self.box.root / "driver.py"
        driver.write_text(DRIVER)
        options = {"command": self.box.probe(suffixes=["one", "two"], ready=str(ready), sleep=30),
                   "base": "account.synthetic.", "folder": str(self.box.folder), "defaults": self.box.defaults()}
        process = subprocess.Popen([sys.executable, "-S", str(driver), str(ROOT / "Tests/Support/synthetic_preferences.py"),
                                    json.dumps(options)], stderr=subprocess.PIPE, text=True, start_new_session=True)
        try:
            deadline = time.monotonic() + 20
            while not ready.exists():
                if process.poll() is not None:
                    self.fail("the helper exited before the probe started: " + process.stderr.read())
                self.assertLess(time.monotonic(), deadline, "the probe never started")
                time.sleep(0.05)
            os.killpg(process.pid, signal.SIGTERM)
            _, stderr = process.communicate(timeout=20)
        finally:
            if process.poll() is None:
                os.killpg(process.pid, signal.SIGKILL)
                process.wait()
        self.assertEqual(process.returncode, 128 + signal.SIGTERM, stderr)
        self.assertIn("checked 2 domain(s), removed 2 file(s), 0 problem(s)", stderr)
        self.box.settle()
        self.assertEqual(self.box.names(), [])


class CommandLineTests(unittest.TestCase):
    def test_the_probe_command_follows_the_options(self):
        with mock.patch.object(helper, "run", return_value=7) as run:
            status = helper.main(["--namespace", "account.synthetic.", "--manifest", "owned.json", "--timeout", "15",
                                  "--", "probe", "--flag", "value"])
        self.assertEqual(status, 7)
        run.assert_called_once_with(["probe", "--flag", "value"], "account.synthetic.", Path("owned.json"), 15.0)

    def test_invalid_invocations_are_rejected(self):
        for argv in ([], ["--namespace", "account.synthetic."], ["--", "probe"],
                     ["--namespace", "com.apple.", "--", "probe"], ["--empty-since", "marker", "--", "probe"],
                     ["--empty-since", "marker", "--namespace", "account.synthetic."],
                     ["--folder", "folder", "--namespace", "account.synthetic.", "--", "probe"]):
            with self.subTest(argv=argv), mock.patch.object(helper, "run") as run, \
                    mock.patch.object(helper, "remove_empty_since") as remove, \
                    contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as raised:
                helper.main(argv)
            self.assertEqual(raised.exception.code, 2)
            run.assert_not_called()
            remove.assert_not_called()


class EmptySinceTests(SandboxTestCase):
    """The cleanup after XCTest: names tell nothing about the owner, so only a file without values may go."""

    def setUp(self):
        super().setUp()
        self.marker = self.box.root / "tests-start"
        self.marker.touch()
        self.start = self.marker.stat().st_mtime

    def file(self, name, data=EMPTY, age=-1):
        path = self.box.write(name, data)
        os.utime(path, (self.start - age, self.start - age))
        return path.name

    def sweep(self, clock=None):
        clock = clock or FakeClock()
        with mock.patch.object(helper, "time", clock.module), \
                mock.patch.object(helper, "run_defaults", side_effect=AssertionError("defaults was called")), \
                contextlib.redirect_stdout(io.StringIO()) as stdout:
            status = helper.main(["--empty-since", str(self.marker), "--folder", str(self.box.folder)])
        self.assertEqual(status, 0)
        return stdout.getvalue(), clock.waits

    def test_only_empty_files_of_one_use_names_written_since_the_marker_go(self):
        for name in (f"MeetingLocationTests.{UUID_A}", f"EditModeConsent-{UUID_A}-A", UUID_B, f"brand-tests-{UUID_A.lower()}",
                     f"ai.pichi.voice.regression.debug.private-profile.{HASH_A}", f"ai.pichi.fluidserve-fixture.{UUID_A}"):
            self.file(name)
        kept = [self.file(f"MeetingLocationTests.{UUID_B}", age=1),  # an earlier run's
                self.file("MeetingLocationTests"), self.file(f"MeetingLocationTests.{UUID_A[:-1]}"),
                *(self.file(f"{vendor}.example.flags.{UUID_A}") for vendor in ("com", "org", "net", "io")),
                self.file("ai.pichi.voice"),
                self.file(f"ai.pichi.voice.private-profile.{HASH_A}"),
                self.file(f"ai.pichi.voice.debug.private-profile.{HASH_A}"),
                self.file(f"local.voice.unbundled.private-profile.{HASH_A}")]
        target = self.box.root / "outside.plist"
        target.write_bytes(EMPTY)
        (self.box.folder / f"Linked.{UUID_A}.plist").symlink_to(target)
        os.link(target, self.box.folder / f"Linked.{UUID_B}.plist")
        kept += [f"Linked.{UUID_A}.plist", f"Linked.{UUID_B}.plist"]
        lock = self.box.folder / f"MeetingLocationTests.{UUID_A}.plist.lockfile"
        lock.write_bytes(EMPTY)
        output, waits = self.sweep()
        self.assertEqual(output, "Preference files written during the tests: removed 6, kept 0 that hold values.\n")
        self.assertEqual(waits, [])
        self.assertEqual(self.box.names(), sorted([*kept, lock.name]))

    def test_a_suite_cleared_at_the_very_end_is_waited_for(self):
        name = f"MeetingLocationTests.{UUID_A}"
        self.file(name, b"bplist00 synthetic value")
        self.box.pending.write_text(json.dumps([name]))
        clock = FakeClock()
        clock.during_wait = lambda: self.box.settle() if len(clock.waits) == 3 else None
        output, waits = self.sweep(clock)
        self.assertIn("removed 1, kept 0 that hold values.", output)
        self.assertEqual(waits, [1, 1, 1])
        self.assertEqual(self.box.names(), [])

    def test_a_file_with_values_stays_after_a_bounded_wait_and_is_named_by_shape(self):
        value = b"v" * len(EMPTY)  # the size of an empty file does not make it one
        kept = [self.file(f"Order.{UUID_A}", value), self.file(f"Order.{UUID_B}", b"bplist00 synthetic value")]
        self.file(f"MeetingLocationTests.{UUID_A}")
        output, waits = self.sweep()
        self.assertIn("removed 1, kept 2 that hold values (2 Order.<UUID>).", output)
        self.assertEqual(sum(waits), helper.SETTLE_SECONDS)
        self.assertEqual(self.box.names(), sorted(kept))

    def test_the_inherited_suites_nobody_clears_go_without_a_wait(self):
        self.file(f"AutomaticDictionarySuggestionPolicyTests.{UUID_A}", b"bplist00 synthetic value")
        old = self.file(f"AutomaticDictionarySuggestionPolicyTests.{UUID_B}", b"bplist00 synthetic value", age=1)
        output, waits = self.sweep()
        self.assertIn("removed 1, kept 0 that hold values.", output)
        self.assertEqual((waits, self.box.names()), ([], [old]))

    def test_a_file_that_gets_values_while_the_others_are_removed_stays(self):
        first, second = sorted(self.box.folder / self.file(f"MeetingLocationTests.{uuid}") for uuid in (UUID_A, UUID_B))
        is_empty = helper.is_empty

        def look(path):
            if path == second and not first.exists():
                second.write_bytes(b"bplist00 synthetic value")  # its test still runs
            return is_empty(path)

        with mock.patch.object(helper, "is_empty", side_effect=look):
            output, _ = self.sweep()
        self.assertIn("removed 1, kept 1 that hold values (1 MeetingLocationTests.<UUID>).", output)
        self.assertEqual(self.box.names(), [second.name])

    def test_a_file_another_cleanup_takes_first_is_neither_an_error_nor_waited_for(self):
        name = f"MeetingLocationTests.{UUID_A}"
        self.file(name)
        with mock.patch.object(Path, "unlink", side_effect=FileNotFoundError):
            output, _ = self.sweep()
        self.assertIn("removed 0, kept 0 that hold values.", output)
        path = self.box.folder / self.file(name, b"bplist00 synthetic value")
        output, waits = self.sweep(FakeClock(path.unlink))
        self.assertIn("removed 0, kept 0 that hold values.", output)
        self.assertEqual(waits, [1])
        path = self.box.folder / self.file(name)
        looks = iter([lambda: True, path.unlink])  # it goes between the last two looks
        with mock.patch.object(helper, "is_empty", side_effect=lambda _: next(looks)()):
            output, _ = self.sweep()
        self.assertIn("removed 0, kept 0 that hold values.", output)


class OneTimeCleanupTests(SandboxTestCase):
    NOW = 1_800_000_000.0

    def entry(self, name, age_hours, data=EMPTY):
        path = self.box.write(name, data)
        moment = self.NOW - age_hours * 3600
        os.utime(path, (moment, moment))
        return path

    def run_cleaner(self, *argv, lock=None):
        stdout, stderr = io.StringIO(), io.StringIO()
        lock = lock or self.box.root / "missing.lock"
        # Thousands of `defaults` calls exhausted cfprefsd once, so this cleanup makes none and never waits.
        with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr), \
                mock.patch.object(cleaner.helper, "run_defaults", side_effect=AssertionError("defaults was called")), \
                mock.patch.object(cleaner.helper.time, "sleep", side_effect=AssertionError("the cleanup waited")):
            status = cleaner.main(["--lock", str(lock), *argv], folder=self.box.folder, now=self.NOW)
        return status, stdout.getvalue(), stderr.getvalue()

    def populate(self):
        old = [self.entry(f"synthetic-private-settings-{UUID_A}.private-profile.{HASH_A}", 48),
               self.entry(f"synthetic-private-settings-{UUID_B}.private-profile.{HASH_B}", 30),
               self.entry(f"account.synthetic.{UUID_A}", 5, b"bplist00 nonempty"),
               self.entry(f"local.voice.unbundled.private-profile.{HASH_A}", 2)]
        young = self.entry(f"synthetic.file-operation.{UUID_A}", 0.25)
        kept = [self.entry(f"SyntheticStreamingPreference.{UUID_A}", 400), self.entry("com.apple.finder", 400, b"x")]
        return old, young, kept

    def test_listing_counts_shapes_and_changes_nothing(self):
        self.populate()
        before = self.box.names()
        status, stdout, _ = self.run_cleaner()
        self.assertEqual(status, 0)
        self.assertEqual(self.box.names(), before)
        self.assertRegex(stdout, r"\n +2  \(2 empty\) .* synthetic-private-settings-<UUID>\.private-profile\.<H64>\n")
        self.assertRegex(stdout, r"\n +1  \(0 empty\) .* account\.synthetic\.<UUID>\n")
        self.assertIn("Total: 5 files, 4 older than 1 h.", stdout)
        self.assertIn("Kept: 1 other names contain 'synthetic'", stdout)
        self.assertIn("Run again with --delete", stdout)

    def test_delete_removes_only_old_matching_files(self):
        old, young, kept = self.populate()
        profile = old.pop()
        with mock.patch.object(cleaner.helper, "FLUSH_LIMIT", 1):  # the limit is for files that may still be pending
            status, stdout, stderr = self.run_cleaner("--delete")
        self.assertEqual(status, 0, stderr)
        self.assertIn("Kept: 1 profiles of unbundled builds, see --include-unbundled.", stdout)
        self.assertIn("Removed 3 of 3 files.", stdout)
        self.assertEqual(self.box.names(), sorted(path.name for path in [profile, young, *kept]))
        self.assertEqual(kept[1].read_bytes(), b"x")

    def test_profiles_of_unbundled_builds_go_only_on_request(self):
        _, young, kept = self.populate()
        status, stdout, stderr = self.run_cleaner("--delete", "--include-unbundled")
        self.assertEqual(status, 0, stderr)
        self.assertNotIn("see --include-unbundled", stdout)
        self.assertIn("Removed 4 of 4 files.", stdout)
        self.assertEqual(self.box.names(), sorted(path.name for path in [young, *kept]))

    def test_no_age_option_reaches_files_cfprefsd_may_still_hold(self):
        settled = self.entry(f"synthetic.file-operation.{UUID_A}", (helper.SETTLE_SECONDS + 1) / 3600)
        fresh = self.entry(f"synthetic.file-operation.{UUID_B}", (helper.SETTLE_SECONDS - 1) / 3600)
        status, stdout, _ = self.run_cleaner("--delete", "--min-age-hours", "0")
        self.assertEqual((status, settled.exists(), fresh.exists()), (0, False, True), stdout)

    def test_delete_reports_a_file_it_could_not_remove(self):
        name = f"synthetic.file-operation.{UUID_A}"
        self.entry(name, 48)
        with mock.patch.object(Path, "unlink", side_effect=PermissionError("not allowed")):
            status, stdout, stderr = self.run_cleaner("--delete")
        self.assertEqual(status, 1)
        self.assertIn("Removed 0 of 1 files.", stdout)
        self.assertIn(f"Not removed: {name}.plist is still in ", stderr)

    def test_delete_waits_for_a_regression_run(self):
        self.populate()
        lock = self.box.root / "regression.lock"
        lock.mkdir()
        (lock / "pid").write_text(f"{os.getpid()}\n")
        before = self.box.names()
        status, _, stderr = self.run_cleaner("--delete", lock=lock)
        self.assertEqual(status, 2)
        self.assertIn(f"process {os.getpid()}", stderr)
        self.assertEqual(self.box.names(), before)

    def test_a_lock_without_a_live_owner_does_not_block(self):
        lock = self.box.root / "regression.lock"
        lock.mkdir()
        self.assertEqual(cleaner.lock_holder(lock), "unknown")
        finished = subprocess.run([sys.executable, "-c", "import os; print(os.getpid())"],
                                  capture_output=True, text=True, check=True)
        (lock / "pid").write_text(finished.stdout)
        self.assertIsNone(cleaner.lock_holder(lock))
        self.assertIsNone(cleaner.lock_holder(self.box.root / "missing.lock"))


if __name__ == "__main__":
    unittest.main()
