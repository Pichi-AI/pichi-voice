import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("macos_regression", ROOT / "scripts/dev/macos-regression.py")
RUNNER = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(RUNNER)


class RegressionConfigurationTests(unittest.TestCase):
    def target(self, variables=None):
        return {"TestBundlePath": "__TESTROOT__/Debug/Synthetic.xctest",
                "EnvironmentVariables": variables or {}}

    def test_format_one_defaults_and_existing_injection_are_preserved(self):
        target = self.target({"DYLD_INSERT_LIBRARIES": "synthetic-runtime", "EXISTING": "value"})
        self.assertEqual(RUNNER.configure_targets({"SyntheticTests": target}, {}), 1)
        self.assertEqual(target["EnvironmentVariables"], {
            "DYLD_INSERT_LIBRARIES": "synthetic-runtime", "EXISTING": "value",
            "FLUIDVOICE_MIC_PHASE1": "disabled", "PICHI_INTERFACE_LANGUAGE": "en"})

    def test_all_nested_format_two_targets_receive_explicit_fixture_values(self):
        first, second = self.target(), self.target({"PICHI_S1_MINI_MODEL_PATH": "old"})
        del first["EnvironmentVariables"]
        first["TestingEnvironmentVariables"] = {"XCInjectBundleInto": "__TESTROOT__/Synthetic.app"}
        second["UITargetAppEnvironmentVariables"] = {"PICHI_INTERFACE_LANGUAGE": "en"}
        value = {"TestConfigurations": [{"TestTargets": [first]}, {"TestTargets": [second]}],
                 "__xctestrun_metadata__": {"FormatVersion": 2, "EnvironmentVariables": {"untouched": "1"}}}
        environment = {"PICHI_GIGAAM_APP_TEST_AUDIO": "/synthetic fixture/речь.wav",
                       "PICHI_S1_MINI_MODEL_PATH": "/synthetic-model",
                       "FLUIDAUDIO_PARAKEET_MODEL_DIR": "/synthetic-parakeet",
                       "FLUIDVOICE_REPLAY_MEETING_DIRS": "/synthetic-meeting",
                       "FV_EDGE_REPLAY_DIR": "/synthetic-replay", "TEST_CUSTOM_FONTS": "1",
                       "PICHI_INTERFACE_LANGUAGE": "ru", "FLUIDVOICE_MIC_PHASE1": "1", "REGISTRY_URL": "https://127.0.0.1:9",
                       "CI": "true", "GITHUB_ACTIONS": "true", "UNRELATED_SECRET": "never-copy"}
        self.assertEqual(RUNNER.configure_targets(value, environment), 2)
        for target in (first, second):
            for key, variables in target.items():
                if key.endswith("EnvironmentVariables"):
                    self.assertEqual(variables["PICHI_GIGAAM_APP_TEST_AUDIO"], environment["PICHI_GIGAAM_APP_TEST_AUDIO"])
                    self.assertEqual(variables["PICHI_S1_MINI_MODEL_PATH"], "/synthetic-model")
                    self.assertEqual(variables["PICHI_INTERFACE_LANGUAGE"], "ru")
                    self.assertEqual(variables["FLUIDVOICE_MIC_PHASE1"], "disabled")
                    self.assertEqual(variables["REGISTRY_URL"], "https://127.0.0.1:9", "where the app gets its models from")
                    self.assertNotIn("UNRELATED_SECRET", variables)
                    self.assertNotIn("CI", variables)
                    self.assertNotIn("GITHUB_ACTIONS", variables)
        self.assertEqual(value["__xctestrun_metadata__"]["EnvironmentVariables"], {"untouched": "1"})
        self.assertEqual(first["TestingEnvironmentVariables"]["XCInjectBundleInto"], "__TESTROOT__/Synthetic.app")

    def test_run_home_reaches_every_target_and_cannot_come_from_the_caller_environment(self):
        first, second = self.target(), self.target()
        value = {"TestConfigurations": [{"TestTargets": [first]}, {"TestTargets": [second]}]}
        # A home inherited from the caller's shell is not a test fixture and must not leak in.
        self.assertEqual(RUNNER.configure_targets(value, {"CFFIXED_USER_HOME": "/caller"}), 2)
        self.assertNotIn("CFFIXED_USER_HOME", first["EnvironmentVariables"])
        self.assertEqual(RUNNER.configure_targets(value, {}, {"CFFIXED_USER_HOME": "/run/home"}), 2)
        for target in (first, second):
            self.assertEqual(target["EnvironmentVariables"]["CFFIXED_USER_HOME"], "/run/home")

    def test_configured_spec_carries_the_run_home_only_when_one_is_given(self):
        with tempfile.TemporaryDirectory() as directory:
            products = Path(directory)
            marker = products / "marker"
            marker.touch()
            source = products / "Fluid_macosx-synthetic.xctestrun"
            source.write_bytes(plistlib.dumps({"SyntheticTests": self.target()}))
            os.utime(source, ns=(marker.stat().st_mtime_ns, marker.stat().st_mtime_ns))
            for home, expected in ((None, None), (Path(directory) / "home", str(Path(directory) / "home"))):
                output = io.StringIO()
                with patch.dict(os.environ, {}, clear=True), contextlib.redirect_stdout(output), contextlib.redirect_stderr(io.StringIO()):
                    RUNNER.configure(products, marker, "home-run", home)
                variables = plistlib.loads(Path(output.getvalue().strip()).read_bytes())["SyntheticTests"]["EnvironmentVariables"]
                self.assertEqual(variables.get("CFFIXED_USER_HOME"), expected)

    def test_missing_targets_and_invalid_environment_fail_closed(self):
        for value in ({"TestConfigurations": []}, {"target": {"TestBundlePath": "a", "EnvironmentVariables": []}}):
            with self.assertRaises(ValueError):
                RUNNER.configure_targets(value, {})

    def test_fresh_spec_is_required_and_configured_spec_keeps_testroot(self):
        with tempfile.TemporaryDirectory() as directory:
            products = Path(directory)
            marker = products / "marker"
            source = products / "Fluid_macosx-synthetic.xctestrun"
            source.write_bytes(plistlib.dumps({"SyntheticTests": self.target()}))
            marker.touch()
            os.utime(source, ns=(1, 1))
            with self.assertRaises(ValueError):
                RUNNER.configure(products, marker, "test-run")
            os.utime(source, ns=(marker.stat().st_mtime_ns, marker.stat().st_mtime_ns))
            output = io.StringIO()
            with patch.dict(os.environ, {}, clear=True), contextlib.redirect_stdout(output), contextlib.redirect_stderr(io.StringIO()):
                RUNNER.configure(products, marker, "test-run")
            destination = Path(output.getvalue().strip())
            self.assertEqual(destination.parent, source.parent)
            self.assertEqual(plistlib.loads(destination.read_bytes())["SyntheticTests"]["TestBundlePath"],
                             "__TESTROOT__/Debug/Synthetic.xctest")
            (products / "Fluid_second.xctestrun").write_bytes(source.read_bytes())
            with self.assertRaises(ValueError):
                RUNNER.configure(products, marker, "ambiguous")


class RegressionResultTests(unittest.TestCase):
    @staticmethod
    def report(**overrides):
        return dict(result="Passed", totalTestCount=5, passedTests=2, failedTests=0,
                    skippedTests=2, expectedFailures=1, **overrides)

    def summarize(self, value, status=0):
        with contextlib.redirect_stdout(io.StringIO()) as output:
            status = RUNNER.summarize(value, status)
        return status, output.getvalue()

    def test_expected_failures_are_accounted_for_separately(self):
        status, text = self.summarize(self.report())
        self.assertEqual(status, 0)
        self.assertIn("5 total, 2 passed, 0 failed, 2 skipped, 1 expected failures", text)

    def test_failure_exit_or_incomplete_result_cannot_be_reported_as_passed(self):
        self.assertEqual(self.summarize(self.report(), 65)[0], 1)
        for change in ({"result": "Failed"}, {"result": "unknown"},
                       {"failedTests": 1, "passedTests": 1},
                       {"totalTestCount": 2, "passedTests": 0, "skippedTests": 2, "expectedFailures": 0}):
            self.assertEqual(self.summarize(self.report() | change)[0], 1)

    def test_missing_negative_boolean_or_inconsistent_counts_are_rejected(self):
        for change in ({"passedTests": None}, {"failedTests": -1}, {"skippedTests": True},
                       {"totalTestCount": 6}, {"result": None}):
            with self.assertRaises(ValueError):
                self.summarize(self.report() | change)
        with self.assertRaises(ValueError):
            self.summarize([])


class RegressionCommandTests(unittest.TestCase):
    """Exercise shell failure propagation using fake tools, never Xcode or app/audio."""

    def run_command(self, build_status=0, test_status=0, report_status=0, homes=None, prepare=None, extra=None, shared_lock=False,
                    sweeper=None):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        root = Path(temporary.name) / "worktree"
        root.mkdir()
        # The lock and the homes of a test belong to the test, never to the machine it runs on.
        # The homes root must be its own physical path (/var is a link to /private/var on macOS).
        self.homes = Path(homes) if homes else Path(os.path.realpath(temporary.name)) / "homes"
        self.lock = Path(temporary.name) / "regression.lock"
        self.preferences = Path(temporary.name) / "Preferences"
        self.preferences.mkdir()
        self.root = root
        if prepare:
            prepare(self.homes)
        scripts = root / "scripts/dev"
        scripts.mkdir(parents=True)
        for name in ("macos.sh", "macos-regression.py", "assert-worktree.sh"):
            shutil.copyfile(ROOT / "scripts/dev" / name, scripts / name)
        (root / "Tests/Support").mkdir(parents=True)
        (root / "Tests/Support/synthetic_preferences.py").write_text(
            sweeper or (ROOT / "Tests/Support/synthetic_preferences.py").read_text())
        tools = root / "fake-tools"
        tools.mkdir()
        mocks = {
            "uname": "#!/bin/sh\nprintf '%s\\n' Darwin\n",
            "git": '''#!/bin/sh
case "$*" in
    "rev-parse --show-toplevel") printf '%s\\n' "$SYNTHETIC_ROOT" ;;
    "rev-parse --absolute-git-dir") printf '%s/worktrees/test\\n' "$SYNTHETIC_ROOT" ;;
    "rev-parse --path-format=absolute --git-common-dir") printf '%s/.git\\n' "$SYNTHETIC_ROOT" ;;
    "rev-parse HEAD") printf '%040d\\n' 1 ;;
    "status --porcelain") exit 0 ;;
    *) exit 1 ;;
esac
''',
            "xcodebuild": '''#!/usr/bin/env python3
import os, pathlib, plistlib, sys, time
root = pathlib.Path(os.environ["SYNTHETIC_ROOT"])
with (root / "calls.txt").open("a") as out: out.write(" ".join(sys.argv[1:]) + "\\n")
if "build-for-testing" in sys.argv:
    if int(os.environ["SYNTHETIC_BUILD_STATUS"]): sys.exit(int(os.environ["SYNTHETIC_BUILD_STATUS"]))
    products = root / ".build/XcodeRegression/Build/Products"
    products.mkdir(parents=True)
    if "SYNTHETIC_TIMES" in os.environ:
        # The build began this many seconds ago, and the packages were there this many seconds ago.
        began, ready = (time.time() - int(seconds) for seconds in os.environ["SYNTHETIC_TIMES"].split())
        os.utime(next(root.glob(".build/regression/*/build-start")), (began, began))
        (root / ".build/SourcePackages").mkdir(exist_ok=True)
        (root / ".build/SourcePackages/workspace-state.json").touch()
        os.utime(root / ".build/SourcePackages/workspace-state.json", (ready, ready))
    (products / "Fluid_macosx-synthetic.xctestrun").write_bytes(plistlib.dumps({"TestConfigurations": [{"TestTargets": [{"TestBundlePath": "__TESTROOT__/Synthetic.xctest"}]}]}))
else:
    spec = pathlib.Path(sys.argv[sys.argv.index("-xctestrun")+1])
    target = plistlib.loads(spec.read_bytes())["TestConfigurations"][0]["TestTargets"][0]
    assert target["EnvironmentVariables"]["FLUIDVOICE_MIC_PHASE1"] == "disabled"
    assert target["EnvironmentVariables"]["PICHI_GIGAAM_APP_TEST_AUDIO"] == "/synthetic fixture.wav"
    home = pathlib.Path(target["EnvironmentVariables"].get("CFFIXED_USER_HOME", "none"))
    owner = pathlib.Path(str(home) + ".owner")
    (root / "home-during-tests.txt").write_text("\\n".join([
        str(home), str((home / "Library/Application Support").is_dir()), str((home / "Library/Caches").is_dir()),
        owner.read_text().strip() if owner.exists() else "no owner",
        " ".join(sorted(str(path.relative_to(home)) for path in home.rglob("*") if path.is_file()))]))
    for name in os.environ.get("SYNTHETIC_SUITES", "").split():
        (pathlib.Path(os.environ["PICHI_REGRESSION_PREFERENCES"]) / f"{name}.plist").write_bytes(plistlib.dumps({}, fmt=plistlib.FMT_BINARY))
    sys.exit(int(os.environ["SYNTHETIC_TEST_STATUS"]))
''',
            # Like the real command it fails when there is nothing to delete.
            "defaults": '''#!/bin/sh
tests=before; grep -q test-without-building "$SYNTHETIC_ROOT/calls.txt" && tests=after
[ -d "$HOME/Library/Caches/pichi-voice-regression.lock" ] && lock=held || lock=free
printf '%s\\n' "$* | lock $lock | $tests the tests" >> "$SYNTHETIC_ROOT/settings.txt"
exit 1
''',
            # Called once the lock is free. When asked to, it is the moment the next run takes it and this one is stopped.
            "du": '''#!/bin/sh
if [ -n "$SYNTHETIC_STOPPED_AFTER_TESTS" ]; then
    mkdir "$PICHI_REGRESSION_LOCK" && echo next > "$PICHI_REGRESSION_LOCK/pid"
    kill -TERM "$(sed -n 4p "$SYNTHETIC_ROOT/home-during-tests.txt")"
fi
printf '4.0K\\t%s\\n' "$2"
''',
            "xcrun": '''#!/usr/bin/env python3
import json, os, sys
if int(os.environ["SYNTHETIC_REPORT_STATUS"]): sys.exit(int(os.environ["SYNTHETIC_REPORT_STATUS"]))
failed = int(os.environ["SYNTHETIC_TEST_STATUS"]) != 0
print(json.dumps(dict(result="Failed" if failed else "Passed", totalTestCount=3, passedTests=1 if failed else 2, failedTests=1 if failed else 0, skippedTests=1, expectedFailures=0)))
'''}
        for name, source in mocks.items():
            path = tools / name
            path.write_text(source)
            path.chmod(0o755)
        environment = dict(os.environ, PATH=f"{tools}:{os.environ['PATH']}", SYNTHETIC_ROOT=str(root),
                           SYNTHETIC_BUILD_STATUS=str(build_status), SYNTHETIC_TEST_STATUS=str(test_status),
                           SYNTHETIC_REPORT_STATUS=str(report_status),
                           PICHI_GIGAAM_APP_TEST_AUDIO="/synthetic fixture.wav", PICHI_REGRESSION_HOMES=str(self.homes),
                           PICHI_REGRESSION_LOCK=str(self.lock), PICHI_REGRESSION_PREFERENCES=str(self.preferences))
        environment.update(extra or {})
        environment.pop("PICHI_INTERFACE_LANGUAGE", None)
        if shared_lock:  # the lock of the machine, on a machine of the test's own
            del environment["PICHI_REGRESSION_LOCK"]
            environment["HOME"] = temporary.name
        result = subprocess.run(["bash", "scripts/dev/macos.sh", "regression", "-only-testing:SyntheticTests"],
                                cwd=root, env=environment, capture_output=True, text=True)
        runs = list((root / ".build/regression").iterdir()) if (root / ".build/regression").exists() else []
        self.assertEqual(len(runs), 1, result.stderr)
        return result, runs[0], (root / "calls.txt").read_text() if (root / "calls.txt").exists() else ""

    def test_build_failure_does_not_start_tests_and_persists_status(self):
        result, run, calls = self.run_command(build_status=65)
        self.assertEqual(result.returncode, 65, result.stderr)
        self.assertNotIn("test-without-building", calls)
        self.assertIn("tests were not run", (run / "summary.txt").read_text())

    def test_success_retains_actual_summary_and_upstream_exclusion(self):
        result, run, calls = self.run_command()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("-only-testing:SyntheticTests", calls)
        self.assertIn("-skip-testing:FluidDictationIntegrationTests/DictationE2ETests/testDictationEndToEnd_whisperTiny_transcribesFixture", calls)
        self.assertEqual(json.loads((run / "summary.json").read_text())["skippedTests"], 1)
        self.assertIn("3 total, 2 passed, 0 failed, 1 skipped", (run / "summary.txt").read_text())

    def test_regression_uses_its_own_identity_and_derived_data(self):
        _, _, calls = self.run_command()
        build, run = calls.splitlines()[:2]
        self.assertIn("PICHI_BUNDLE_IDENTIFIER=ai.pichi.voice.regression", build)
        self.assertIn("build-for-testing", build)
        self.assertIn("test-without-building", run)
        for call in (build, run):
            self.assertIn(".build/XcodeRegression", call)
            self.assertNotIn(".build/Xcode ", call)

    def test_the_coverage_switch_adds_the_flags_to_both_xcodebuild_calls_and_nothing_else_changes(self):
        flags = ("-enableCodeCoverage YES", "ENABLE_CODE_COVERAGE=YES", "CLANG_COVERAGE_MAPPING=YES")
        _, run, calls = self.run_command(extra={"PICHI_REGRESSION_COVERAGE": "1"})
        build, tests = calls.splitlines()[:2]
        for call in (build, tests):
            for flag in flags:
                self.assertIn(flag, call)
        self.assertIn("Code coverage: on", (run / "run.txt").read_text())
        _, run, calls = self.run_command()
        for call in calls.splitlines()[:2]:
            for flag in ("Coverage", "COVERAGE"):
                self.assertNotIn(flag, call)
        self.assertNotIn("Code coverage", (run / "run.txt").read_text())
        _, _, calls = self.run_command(extra={"PICHI_REGRESSION_COVERAGE": "0"})
        self.assertNotIn("COVERAGE", calls)

    def test_test_failure_still_extracts_actual_summary_and_preserves_exit(self):
        result, run, calls = self.run_command(test_status=65)
        self.assertEqual(result.returncode, 65, result.stderr)
        self.assertIn("test-without-building", calls)
        self.assertEqual(json.loads((run / "summary.json").read_text())["failedTests"], 1)
        self.assertIn("1 failed", (run / "summary.txt").read_text())

    def test_unavailable_report_fails_and_cannot_hide_test_failure(self):
        for test_status, expected in ((0, 2), (65, 65)):
            result, run, _ = self.run_command(test_status=test_status, report_status=2)
            self.assertEqual(result.returncode, expected, result.stderr)
            self.assertIn("report unavailable", (run / "summary.txt").read_text())


    def during_tests(self):
        return (self.root / "home-during-tests.txt").read_text().split("\n")

    def test_the_home_of_a_run_lives_outside_the_worktree_and_is_removed_with_its_owner_file(self):
        result, run, _ = self.run_command()
        self.assertEqual(result.returncode, 0, result.stderr)
        home, support, caches, owner, files = self.during_tests()
        self.assertEqual(Path(home).parent, self.homes)
        self.assertEqual(Path(home).name, run.name)
        self.assertEqual((support, caches), ("True", "True"))
        self.assertTrue(owner.isdigit())
        self.assertEqual(files, "")
        self.assertFalse(Path(home).is_relative_to(self.root))
        self.assertFalse((run / "home").exists())
        self.assertEqual(list(self.homes.iterdir()), [])
        self.assertIn("Test home held", (run / "run.txt").read_text())

    def test_the_run_says_where_its_time_went(self):
        # Packages fetched during the build, packages that were there before it, and no packages at all.
        for times, packages, build in (("100 70", 30, 70), ("40 5000", 0, 40), (None, 0, 0)):
            with self.subTest(times):
                _, run, _ = self.run_command(extra={"SYNTHETIC_TIMES": times} if times else {})
                found = dict(re.findall(r"^Seconds for (\w+): (\d+)$", (run / "run.txt").read_text(), re.MULTILINE))
                self.assertEqual(sorted(found), ["build", "packages", "tests"])
                self.assertAlmostEqual(int(found["packages"]), packages, delta=1)
                self.assertAlmostEqual(int(found["build"]), build, delta=15)
                self.assertLess(int(found["tests"]), 15)

    def test_a_given_folder_fills_the_home_and_stays_as_it_was(self):
        with tempfile.TemporaryDirectory() as temporary:
            model = Path(temporary) / "seed folder/Library/Models/net/weight.bin"
            model.parent.mkdir(parents=True)
            model.write_text("weights")
            seed = Path(temporary) / "seed folder"
            result, run, _ = self.run_command(extra={"PICHI_REGRESSION_HOME_SEED": str(seed)})
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(self.during_tests()[4], "Library/Models/net/weight.bin")
            self.assertEqual(model.read_text(), "weights")
            self.assertEqual(list(self.homes.iterdir()), [])
            self.assertIn(f"Test home filled from {seed}\n", (run / "run.txt").read_text())

    def test_a_missing_folder_for_the_home_is_refused_before_the_build(self):
        result, _, calls = self.run_command(extra={"PICHI_REGRESSION_HOME_SEED": "/nowhere/models"})
        self.assertEqual(result.returncode, 1)
        self.assertIn("PICHI_REGRESSION_HOME_SEED is not a folder: /nowhere/models", result.stderr)
        self.assertEqual(calls, "")

    def test_a_failing_run_removes_its_home_too(self):
        result, run, _ = self.run_command(test_status=65)
        self.assertEqual(result.returncode, 65, result.stderr)
        self.assertEqual(list(self.homes.iterdir()), [])

    def test_the_shared_home_option_makes_no_run_home(self):
        result, _, _ = self.run_command(extra={"PICHI_REGRESSION_SHARED_HOME": "1"})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.during_tests()[0], "none")
        self.assertFalse(self.homes.exists())

    def test_a_run_starts_without_the_settings_of_earlier_ones(self):
        result, _, calls = self.run_command(shared_lock=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        identity = re.search(r"PICHI_BUNDLE_IDENTIFIER=(\S+)", calls)[1]
        self.assertEqual((self.root / "settings.txt").read_text(), f"delete {identity}.debug | lock held | before the tests\n")

    def test_the_settings_stay_with_the_shared_home_and_under_a_lock_that_does_not_guard_them(self):
        for options in ({"extra": {"PICHI_REGRESSION_SHARED_HOME": "1"}, "shared_lock": True}, {}):
            with self.subTest(options):
                result, _, _ = self.run_command(**options)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertFalse((self.root / "settings.txt").exists())

    def test_the_empty_preference_files_of_the_tests_go_and_the_result_stays(self):
        suite, other = "MeetingLocationTests.3BCF135F-B7AC-4FA2-9FF0-516F5D04DC95", "com.example.app"
        for test_status in (0, 65):
            result, run, _ = self.run_command(test_status=test_status, extra={"SYNTHETIC_SUITES": f"{suite} {other}"})
            self.assertEqual(result.returncode, test_status, result.stderr)
            self.assertEqual([path.name for path in self.preferences.iterdir()], [f"{other}.plist"])
            self.assertIn("Preference files written during the tests: removed 1, kept 0", (run / "run.txt").read_text())
            self.assertIn("3 total", (run / "summary.txt").read_text())

    def test_the_next_run_starts_only_after_the_preference_files_are_gone(self):
        sweeper = "import os\nprint('lock held:', os.path.isdir(os.environ['PICHI_REGRESSION_LOCK']))\n"
        _, run, _ = self.run_command(sweeper=sweeper)
        self.assertIn("lock held: True", (run / "run.txt").read_text())
        self.assertFalse(self.lock.exists())

    def test_a_run_stopped_after_its_tests_leaves_the_lock_to_the_next_one(self):
        result, _, _ = self.run_command(extra={"SYNTHETIC_STOPPED_AFTER_TESTS": "1"})
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual((self.lock / "pid").read_text(), "next\n")
        self.assertEqual(list(self.homes.iterdir()), [])

    def test_a_failing_preference_cleanup_is_noted_and_never_changes_the_result(self):
        for test_status in (0, 65):
            result, run, _ = self.run_command(test_status=test_status, extra={"PICHI_REGRESSION_PREFERENCES": "/nonexistent"})
            self.assertEqual(result.returncode, test_status, result.stderr)
            self.assertIn("FileNotFoundError", (run / "run.txt").read_text())
            self.assertIn("3 total", (run / "summary.txt").read_text())

    def test_homes_of_runs_whose_owner_is_gone_are_removed_and_nothing_else(self):
        ended = subprocess.Popen(["true"])
        ended.wait()
        running = subprocess.Popen(["sleep", "60"])
        self.addCleanup(lambda: (running.kill(), running.wait()))
        outside = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, outside, True)
        (outside / "precious.txt").write_text("keep")

        def prepare(homes):
            for name, pid in (("killed-run", ended.pid), ("live-run", running.pid), ("not-a-pid", "soon")):
                (homes / name / "Library").mkdir(parents=True)
                (homes / name / "Library" / "data").write_text("x" * 10)
                (homes / f"{name}.owner").write_text(f"{pid}\n")
            (homes / "unowned").mkdir()
            (homes / "note.txt").write_text("not a home")
            # A link that stands where a home should be loses the link and never its target.
            (homes / "linked").symlink_to(outside)
            (homes / "linked.owner").write_text(f"{ended.pid}\n")

        result, _, _ = self.run_command(prepare=prepare)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("killed-run", result.stderr)
        self.assertEqual(sorted(path.name for path in self.homes.iterdir()),
                         ["live-run", "live-run.owner", "not-a-pid", "not-a-pid.owner", "note.txt", "unowned"])
        self.assertEqual((outside / "precious.txt").read_text(), "keep")

    def test_a_homes_folder_that_could_hold_other_data_is_refused_before_anything_is_removed(self):
        ended = subprocess.Popen(["true"])
        ended.wait()
        folder = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, folder, True)
        (folder / "stale").mkdir()
        (folder / "stale" / "keep").write_text("keep")
        (folder / "stale.owner").write_text(f"{ended.pid}\n")
        for homes in (str(folder), f"{folder}///", "relative/homes", "/"):
            with self.subTest(homes=homes):
                result, _, calls = self.run_command(homes=homes, extra={"HOME": str(folder)})
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertIn("PICHI_REGRESSION_HOMES", result.stderr)
                self.assertEqual(calls, "")
                self.assertEqual((folder / "stale" / "keep").read_text(), "keep")

    def test_a_homes_root_that_leads_to_the_home_folder_through_a_link_or_dots_is_refused_before_any_removal(self):
        ended = subprocess.Popen(["true"])
        ended.wait()
        home = Path(os.path.realpath(tempfile.mkdtemp()))
        self.addCleanup(shutil.rmtree, home, True)
        # A stale pair that the sweep would remove if it ever looked inside the home folder.
        (home / "stale").mkdir()
        (home / "stale" / "keep").write_text("keep")
        (home / "stale.owner").write_text(f"{ended.pid}\n")
        (home / "cache").mkdir()
        (home / "link-to-home").symlink_to(home)
        (home / "cache" / "link-to-cache").symlink_to(home / "cache")
        candidates = {
            "symlink to the home folder": str(home / "link-to-home"),
            "dots that resolve to the home folder": f"{home}/cache/..",
            "dots below the home folder": f"{home}/cache/../cache",
            "symlink ancestor of a missing root": str(home / "link-to-home" / "missing"),
            "root folder": "/",
            "root folder with dots": "/tmp/..",
        }
        for name, homes in candidates.items():
            with self.subTest(case=name):
                result, _, calls = self.run_command(homes=homes, extra={"HOME": str(home)})
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertIn("PICHI_REGRESSION_HOMES", result.stderr)
                self.assertEqual(calls, "")
                self.assertNotIn("Removing the test home", result.stderr)
                self.assertEqual((home / "stale" / "keep").read_text(), "keep")
                self.assertTrue((home / "stale.owner").exists())
                self.assertFalse((home / "missing").exists())

    def test_the_homes_folder_is_created_when_it_is_missing(self):
        parent = Path(os.path.realpath(tempfile.mkdtemp()))
        self.addCleanup(shutil.rmtree, parent, True)
        result, _, _ = self.run_command(homes=str(parent / "missing" / "homes"))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.during_tests()[3].isdigit(), True)


if __name__ == "__main__":
    unittest.main()
