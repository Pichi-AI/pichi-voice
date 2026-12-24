"""Portable regressions for layer selection, red results and the receipt of scripts/dev/verify."""
import contextlib
import importlib.machinery
import importlib.util
import io
import json
import os
from pathlib import Path
import re
import shutil
import signal
import socket
import statistics
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

sys.dont_write_bytecode = True
os.environ.pop("PICHI_SPEECH_MODELS", None)  # the gate on GitHub sets it for its own run
ROOT = Path(__file__).resolve().parents[1]
LOADER = importlib.machinery.SourceFileLoader("verify", str(ROOT / "scripts/dev/verify"))
SPEC = importlib.util.spec_from_loader("verify", LOADER)
VERIFY = importlib.util.module_from_spec(SPEC)
LOADER.exec_module(VERIFY)
BUNDLE = "FluidDictationIntegrationTests"
BROKEN = f"{BUNDLE}/AClass/testBroken()"
SKIPPED = f"{BUNDLE}/AClass/testSkipped()"
PASSING = f"{BUNDLE}/AClass/testPassing()"
MODEL = f"{BUNDLE}/CustomDictionaryManualEntryTests/testTrainingTranscribesSpellingsAcrossPronunciationToggle()"
MODELS = (0, {MODEL: "Passed"})
NOTHING = VERIFY.Quarantine(tests=set(), probes=set())
ROOT_FOR_TESTS = Path(__file__).resolve().parents[1]


# The GitHub runner describes its own pull request in these variables, and changed-line-coverage.py reads them to find
# the head of the pull request. These tests build their own repositories and must not see the runner's pull request;
# the tests of that path set the variables themselves.
for _name in ("GITHUB_EVENT_NAME", "GITHUB_EVENT_PATH"):
    os.environ.pop(_name, None)


class FakeReceipt(VERIFY.Receipt):
    """Answers steps from a script of (exit code, test results)."""

    def __init__(self, directory, script):
        super().__init__(directory)
        self.script = list(script)
        self.calls = []
        self.hosts = {}
        self.reports = {}

    def begin(self, name, command, environment=None, hosts=None):
        self.calls.append((name, command, environment))
        self.hosts[name] = hosts
        return {"name": name}

    def wait_for_text(self, entry, text, limit=VERIFY.STEP_LIMIT_SECONDS):
        self.calls.append(("wait", entry["name"], text))

    def join(self, *entries, limit=VERIFY.STEP_LIMIT_SECONDS):
        rows = []
        for entry in entries:
            code, report = self.script.pop(0)
            status = "timed out" if code is None else "passed" if code == 0 else "failed"
            row = {"name": entry["name"], "status": status, "exitCode": code, "seconds": 0, "log": entry["name"]}
            self.reports[entry["name"]] = report
            self.value["steps"].append(row)
            rows.append(row)
        return rows


class LayerTests(unittest.TestCase):
    def test_paths_that_cannot_change_the_app_stay_in_l0(self):
        for path in ("README.md", "docs/development/codex.md", ".github/workflows/pichi-ci.yml", "scripts/dev/macos.sh",
                     "Tests/test_verify.py", "Tests/quarantine.json", "Tests/skip-registry.json"):
            self.assertEqual(VERIFY.choose_layer([path])[0], "L0", path)

    def test_everything_else_takes_l1_even_without_a_rule(self):
        for path in ("Sources/Fluid/ContentView.swift", "Sources/Fluid/Resources/Prompt.md", "Tests/run_ui_contrast_tests.sh",
                     "Tests/FluidDictationIntegrationTests/A.swift", "Fluid.xcodeproj/project.pbxproj", "Package.resolved", "something/new.bin"):
            self.assertEqual(VERIFY.choose_layer([path])[0], "L1", path)

    def test_checks_that_only_the_probe_registry_runs_take_l1(self):
        for path in ("scripts/dev/test-memory-audio-archive.sh", "Tests/test_published_upstream_release.py"):
            self.assertEqual(VERIFY.choose_layer([path])[0], "L1", path)

    def test_a_script_the_project_calls_is_a_build_input(self):
        path = "scripts/dev/stage-sensitive-topic-model.py"
        self.assertEqual(VERIFY.choose_layer([path], "shellScript = \"python3 scripts/dev/stage-sensitive-topic-model.py\";")[0], "L1")
        self.assertEqual(VERIFY.choose_layer(["README.md"], "path = README.md;")[0], "L0")

    def test_the_real_project_names_that_script(self):
        project = (ROOT / "Fluid.xcodeproj/project.pbxproj").read_text()
        self.assertEqual(VERIFY.choose_layer(["scripts/dev/stage-sensitive-topic-model.py"], project)[0], "L1")

    def test_one_app_file_decides_and_the_reason_names_it(self):
        layer, reason = VERIFY.choose_layer(["README.md", "Sources/Fluid/A.swift", "Sources/Fluid/B.swift", "docs/x.md"])
        self.assertEqual(layer, "L1")
        self.assertIn("Sources/Fluid/A.swift and 1 more", reason)

    def test_no_changes_is_still_a_layer(self):
        self.assertEqual(VERIFY.choose_layer([]), ("L0", "no changes against the base"))

    def test_mobile_runs_for_its_own_shared_and_resource_paths(self):
        shared = {"Sources/Fluid/Account/AccountDomain.swift"}
        for path in ("Sources/Mobile/App.swift", "Tests/MobileUITests/A.swift", "Sources/Fluid/Account/AccountDomain.swift",
                     "Vendor/PichiGigaAM/A.swift", "Fluid.xcodeproj/project.pbxproj", "Package.swift",
                     "Sources/Fluid/Localization/Localizable.xcstrings", "Sources/Fluid/Branding/brand-package.json",
                     "scripts/dev/stage-sensitive-topic-model.py", "tools/sensitive_topic_classifier.py",
                     "Sources/MobileActivity/MobileRecordingActivityWidget.swift",
                     "Tests/Fixtures/SensitiveTopics/synthetic-exploratory-v1.jsonl"):
            self.assertTrue(VERIFY.touches_mobile([path], shared), path)
        self.assertFalse(VERIFY.touches_mobile(["Sources/Fluid/ContentView.swift", "docs/a.md"], shared))

    def test_repository_shared_list_has_real_paths(self):
        self.assertIn("Sources/Fluid/Account/AccountDomain.swift", VERIFY.shared_sources())


class VendorTests(unittest.TestCase):
    def names(self, layer, paths):
        with tempfile.TemporaryDirectory() as temporary:
            receipt = FakeReceipt(Path(temporary), [(0, None)] * len(VERIFY.vendor_packages()))
            VERIFY.run_vendor(receipt, layer, paths)
            return [call[0] for call in receipt.calls], len(receipt.value["skipped"])

    def test_only_a_changed_package_runs_in_l1(self):
        others = len(VERIFY.vendor_packages()) - 1
        self.assertEqual(self.names("L1", ["Vendor/PichiGigaAM/Sources/A.swift", "Sources/Fluid/A.swift"]), (["vendor-PichiGigaAM"], others))

    def test_every_package_runs_in_l2(self):
        self.assertEqual(self.names("L2", []), ([f"vendor-{name}" for name in VERIFY.vendor_packages()], 0))

    def test_a_change_in_a_vendored_dependency_runs_the_suites_that_use_it(self):
        others = len(VERIFY.vendor_packages()) - 2
        changed = ["Vendor/onnxruntime-swift-package-manager/objectivec/ort_env.mm"]
        self.assertEqual(self.names("L1", changed),
                         (["vendor-PichiGigaAM", "vendor-onnxruntime-swift-package-manager"], others))

    def test_dependents_follow_path_dependencies_through_other_packages(self):
        manifests = {
            "Leaf": '// .package(url: "https://example.invalid/leaf", from: "1.0.0")\n',
            "Middle": '        .package(path: "../Leaf"),\n',
            "Top": '        .package(name: "Middle", path: "../Middle/"),\n',
            "Other": '        // .package(path: "../Leaf"),\n',
        }
        with tempfile.TemporaryDirectory() as temporary:
            vendor = Path(temporary)
            for name, manifest in manifests.items():
                (vendor / name).mkdir()
                (vendor / name / "Package.swift").write_text(manifest)
            dependents = VERIFY.vendor_dependents(vendor)
        self.assertEqual(VERIFY.affected_vendor_packages({"Leaf"}, dependents), {"Leaf", "Middle", "Top"})
        self.assertEqual(VERIFY.affected_vendor_packages({"Middle"}, dependents), {"Middle", "Top"})
        self.assertEqual(VERIFY.affected_vendor_packages({"Other"}, dependents), {"Other"})
        self.assertEqual(VERIFY.affected_vendor_packages(set(), dependents), set())

    def test_packages_are_the_vendored_ones_with_tests(self):
        packages = VERIFY.vendor_packages()
        self.assertIn("PichiGigaAM", packages)
        self.assertNotIn("WebRTCAudioProcessing", packages)
        self.assertTrue(all((ROOT / "Vendor" / name / "Tests").is_dir() for name in packages))


class ReportTests(unittest.TestCase):
    def test_report_tree_flattens_to_full_test_names(self):
        tree = {"nodeType": "Test Plan", "children": [{"nodeType": "Unit test bundle", "name": "Bundle", "children": [
            {"nodeType": "Test Suite", "name": "AClass", "children": [
                {"nodeType": "Test Case", "name": "testOne()", "result": "Failed",
                 "children": [{"nodeType": "Failure Message", "name": "Boom"}]},
                {"nodeType": "Test Case", "name": "testTwo()", "result": "Skipped"}]}]}]}
        found = {}
        VERIFY.collect(tree, None, None, found)
        self.assertEqual(found, {"Bundle/AClass/testOne()": "Failed", "Bundle/AClass/testTwo()": "Skipped"})

    def test_unreadable_or_empty_report_never_counts(self):
        with patch.object(VERIFY.subprocess, "check_output", side_effect=OSError("no xcrun")):
            self.assertIsNone(VERIFY.bundle_results("missing"))
        with patch.object(VERIFY.subprocess, "check_output", return_value=b'{"testNodes": []}'):
            self.assertIsNone(VERIFY.bundle_results("empty"))

    def test_a_passed_step_without_a_report_turns_red(self):
        row = {"status": "passed"}
        with patch.object(VERIFY, "bundle_results", return_value=None):
            self.assertEqual(VERIFY.report_results(row, "missing"), {})
        self.assertEqual(row["status"], "failed")
        self.assertIn("report", row["note"])

    def test_a_timed_out_step_keeps_its_status(self):
        row = {"status": "timed out"}
        self.assertEqual(VERIFY.report_results(row, None), {})
        self.assertEqual(row["status"], "timed out")


class SideBySideTests(unittest.TestCase):
    def run_script(self, script, quarantine=NOTHING, layer="L1", part="all"):
        with tempfile.TemporaryDirectory() as temporary:
            receipt = FakeReceipt(Path(temporary), script)
            with patch.object(VERIFY, "xctest_results", side_effect=lambda row: VERIFY.report_results(row, row["name"] if receipt.reports[row["name"]] else None)), \
                    patch.object(VERIFY, "bundle_results", side_effect=lambda name: receipt.reports[name]), \
                    patch.object(VERIFY, "artifact_directory", return_value=None):
                found = VERIFY.run_xctest_and_probes(receipt, quarantine, 8, layer, part)
            receipt.finish()
            return receipt, found

    def test_the_probes_part_starts_probes_without_waiting_for_a_build(self):
        receipt, found = self.run_script([(0, None)], part="probes")
        self.assertEqual([call[0] for call in receipt.calls], ["probes"])
        self.assertEqual(found, {})
        self.assertEqual(receipt.value["result"], "passed")

    def test_a_probe_shard_starts_only_its_own_probes_and_records_them(self):
        names = {}
        for part in ("probes-1", "probes-2"):
            receipt, found = self.run_script([(0, None)], part=part)
            self.assertEqual([call[0] for call in receipt.calls], ["probes"])
            command = receipt.calls[0][1]
            names[part] = [command[index + 1] for index, item in enumerate(command) if item == "--only"]
            self.assertEqual(receipt.value["probesSelected"], names[part])
            self.assertEqual(found, {})
            self.assertEqual(receipt.value["result"], "passed")
        self.assertFalse(set(names["probes-1"]) & set(names["probes-2"]))
        self.assertEqual(sorted(names["probes-1"] + names["probes-2"]), VERIFY.probe_selection(NOTHING))

    def test_the_whole_probes_part_records_every_probe_it_runs(self):
        receipt, _ = self.run_script([(0, None)], part="probes")
        self.assertEqual(receipt.value["probesSelected"], VERIFY.probe_selection(NOTHING))

    def test_a_shard_does_not_run_the_probes_of_the_other_one_when_quarantine_applies(self):
        victim = VERIFY.probe_selection(NOTHING, "probes-1")[0]
        receipt, _ = self.run_script([(0, None)], VERIFY.Quarantine(tests=set(), probes={victim}), part="probes-1")
        self.assertNotIn(victim, receipt.calls[0][1])
        self.assertNotIn(victim, receipt.value["probesSelected"])

    def test_a_shard_whose_probes_are_all_quarantined_runs_nothing_instead_of_every_probe(self):
        everything = {probe.name for probe in VERIFY.RUNNER.PROBES}
        receipt, _ = self.run_script([], VERIFY.Quarantine(tests=set(), probes=everything), part="probes-2")
        self.assertEqual(receipt.calls, [])
        self.assertEqual({item["name"] for item in receipt.value["skipped"]}, {"probes"})

    def test_a_red_probe_shard_stays_red(self):
        receipt, _ = self.run_script([(1, None)], part="probes-2")
        self.assertEqual(receipt.value["result"], "failed")

    def test_the_xctest_part_runs_no_probes(self):
        receipt, found = self.run_script([(0, {PASSING: "Passed"}), MODELS], part="xctest")
        self.assertEqual([call[0] for call in receipt.calls], ["xctest", "xctest-models"])
        self.assertEqual(found, {PASSING: "Passed", MODEL: "Passed"})

    def test_a_red_probe_part_stays_red(self):
        receipt, _ = self.run_script([(1, None)], part="probes")
        self.assertEqual(receipt.value["result"], "failed")

    def test_a_timeout_after_waiting_for_the_regression_lock_says_so(self):
        with patch.object(VERIFY, "waited_for_lock", return_value=True):
            receipt, _ = self.run_script([(None, None), MODELS], part="xctest")
        row = receipt.value["steps"][0]
        self.assertEqual(row["status"], "timed out")
        self.assertIn("waiting for the regression tests of another worktree", row["note"])

    def test_the_lock_wait_is_read_from_the_step_log(self):
        with tempfile.TemporaryDirectory() as temporary:
            log = Path(temporary) / "xctest.log"
            log.write_text("build\nWaiting for the tests of /other/worktree (pid 42) to finish.\n")
            self.assertTrue(VERIFY.waited_for_lock({"log": str(log)}))
            log.write_text("build\ntests\n")
            self.assertFalse(VERIFY.waited_for_lock({"log": str(log)}))
            self.assertFalse(VERIFY.waited_for_lock({"log": str(Path(temporary) / "missing.log")}))

    def test_probes_start_after_the_build_and_both_are_joined(self):
        receipt, found = self.run_script([(0, {PASSING: "Passed"}), (0, None), MODELS])
        self.assertEqual([call[0] for call in receipt.calls], ["xctest", "wait", "probes", "xctest-models"])
        self.assertEqual(receipt.calls[1][2], VERIFY.BUILD_FINISHED)
        products = f"{VERIFY.ROOT}/.build/XcodeRegression/"
        self.assertEqual(receipt.hosts, {"xctest": products, "probes": None, "xctest-models": products})
        self.assertEqual(receipt.value["result"], "passed")
        self.assertEqual(found, {PASSING: "Passed", MODEL: "Passed"})

    def test_xctest_runs_serially(self):
        receipt, _ = self.run_script([(0, {PASSING: "Passed"}), (0, None), MODELS])
        self.assertEqual(receipt.calls[0][2], VERIFY.NO_MODELS)
        self.assertFalse(any("parallel" in argument for argument in receipt.calls[0][1]))

    def test_a_red_xctest_stays_red(self):
        receipt, _ = self.run_script([(65, {BROKEN: "Failed"}), (0, None), MODELS])
        self.assertEqual(receipt.value["result"], "failed")

    def test_red_probes_stay_red(self):
        receipt, _ = self.run_script([(0, {PASSING: "Passed"}), (1, None), MODELS])
        self.assertEqual(receipt.value["result"], "failed")

    def test_a_timed_out_run_stays_red(self):
        receipt, _ = self.run_script([(None, {BROKEN: "Failed"}), (0, None), MODELS])
        self.assertEqual(receipt.value["steps"][0]["status"], "timed out")
        self.assertEqual(receipt.value["result"], "failed")

    def test_missing_report_is_red_even_with_exit_zero(self):
        receipt, _ = self.run_script([(0, None), (0, None), MODELS])
        self.assertEqual(receipt.value["result"], "failed")

    def test_quarantined_tests_do_not_run(self):
        name, mobile = BROKEN[:-2], f"{VERIFY.MOBILE_BUNDLE}/AClass/testOne"
        receipt, _ = self.run_script([(0, {PASSING: "Passed"}), (0, None), MODELS], VERIFY.Quarantine(tests={name, mobile}, probes=set()))
        self.assertIn(f"-skip-testing:{name}", receipt.calls[0][1])
        self.assertNotIn(f"-skip-testing:{mobile}", receipt.calls[0][1])


    def test_l1_leaves_the_soak_tests_to_l2_and_says_so(self):
        receipt, _ = self.run_script([(0, {PASSING: "Passed"}), (0, None), MODELS])
        for test in VERIFY.L2_ONLY_TESTS:
            self.assertIn(f"-skip-testing:{test}", receipt.calls[0][1])
        self.assertEqual([item["name"] for item in receipt.value["skipped"]], [test.split("/", 1)[1] for test in VERIFY.L2_ONLY_TESTS])
        self.assertEqual(receipt.value["result"], "passed")

    def test_l2_runs_the_soak_tests(self):
        receipt, _ = self.run_script([(0, {PASSING: "Passed"}), (0, None), MODELS], layer="L2")
        self.assertFalse(any(test in argument for test in VERIFY.L2_ONLY_TESTS for argument in receipt.calls[0][1]))
        skipped = {item["name"] for item in receipt.value["skipped"]}
        self.assertFalse(skipped & {test.split("/", 1)[1] for test in VERIFY.L2_ONLY_TESTS})

    def test_every_soak_test_still_exists(self):
        # xcodebuild ignores a -skip-testing that matches nothing, so a renamed soak test would quietly return to L1.
        for test in VERIFY.L2_ONLY_TESTS:
            bundle, test_class, name = test.split("/")
            sources = list((ROOT / "Tests" / bundle).rglob(f"{test_class}*.swift"))
            self.assertTrue(any(f"func {name}(" in source.read_text() for source in sources), test)

    def test_real_model_tests_leave_the_main_suite_and_run_after_it_in_a_run_of_their_own(self):
        receipt, found = self.run_script([(0, {PASSING: "Passed"}), (0, None), MODELS])
        main = receipt.calls[0][1]
        models = receipt.calls[-1]
        self.assertEqual(models[0], "xctest-models")
        for test in VERIFY.REAL_MODEL_TESTS:
            self.assertIn(f"-skip-testing:{test}", main)
            self.assertNotIn(f"-only-testing:{test}", main)
            self.assertIn(f"-only-testing:{test}", models[1])
            self.assertNotIn(f"-skip-testing:{test}", models[1])
        self.assertEqual(models[1][:3], ["bash", "scripts/dev/macos.sh", "regression"])
        self.assertEqual((receipt.calls[0][2], models[2]), (VERIFY.NO_MODELS, {}), "only the main suite is kept from models")
        self.assertEqual(receipt.hosts["xctest-models"], f"{VERIFY.ROOT}/.build/XcodeRegression/")
        self.assertEqual(found, {PASSING: "Passed", MODEL: "Passed"})
        self.assertEqual([row["name"] for row in receipt.value["steps"]], ["xctest", "probes", "xctest-models"])

    def test_a_red_real_model_step_turns_the_gate_red_and_its_results_still_count(self):
        receipt, found = self.run_script([(0, {PASSING: "Passed"}), (0, None), (65, {MODEL: "Failed"})])
        self.assertEqual(receipt.value["result"], "failed")
        self.assertEqual(found, {PASSING: "Passed", MODEL: "Failed"})

    def test_a_real_model_step_without_a_report_is_red(self):
        receipt, _ = self.run_script([(0, {PASSING: "Passed"}), (0, None), (0, None)])
        self.assertEqual(receipt.value["result"], "failed")
        self.assertEqual(receipt.value["steps"][-1]["note"], "no readable test report")

    def test_a_red_main_suite_does_not_hide_the_real_model_tests(self):
        receipt, found = self.run_script([(65, {BROKEN: "Failed"}), (0, None), MODELS])
        self.assertEqual(found, {BROKEN: "Failed", MODEL: "Passed"})

    def test_a_failed_build_runs_no_second_build_for_the_real_model_tests(self):
        with patch.object(VERIFY, "artifact_directory", return_value=None):
            row = {"name": "xctest", "status": "failed", "note": VERIFY.BUILD_FAILED_NOTE}
        with tempfile.TemporaryDirectory() as temporary:
            receipt = FakeReceipt(Path(temporary), [])
            self.assertEqual(VERIFY.run_real_model_tests(receipt, NOTHING, row), {})
        self.assertEqual(receipt.calls, [])
        self.assertEqual(receipt.value["skipped"], [{"name": "xctest-models", "reason": "the build failed, so no test ran"}])

    def test_a_quarantined_real_model_test_stays_out_of_both_steps(self):
        quarantined = VERIFY.REAL_MODEL_TESTS[0]
        receipt, _ = self.run_script([(0, {PASSING: "Passed"}), (0, None), MODELS], VERIFY.Quarantine(tests={quarantined}, probes=set()))
        self.assertEqual(receipt.calls[0][1].count(f"-skip-testing:{quarantined}"), 1)
        self.assertNotIn(f"-only-testing:{quarantined}", receipt.calls[-1][1])
        for test in VERIFY.REAL_MODEL_TESTS[1:]:
            self.assertIn(f"-only-testing:{test}", receipt.calls[-1][1])

    def test_with_every_real_model_test_quarantined_there_is_no_second_step(self):
        receipt, found = self.run_script([(0, {PASSING: "Passed"}), (0, None)],
                                         VERIFY.Quarantine(tests=set(VERIFY.REAL_MODEL_TESTS), probes=set()))
        self.assertEqual([call[0] for call in receipt.calls], ["xctest", "wait", "probes"])
        self.assertEqual(found, {PASSING: "Passed"})
        self.assertIn("xctest-models", {item["name"] for item in receipt.value["skipped"]})

    def test_the_probes_part_runs_no_real_model_test(self):
        receipt, _ = self.run_script([(0, None)], part="probes")
        self.assertEqual([call[0] for call in receipt.calls], ["probes"])

    def test_every_real_model_test_still_exists(self):
        # xcodebuild ignores a -skip-testing and an -only-testing that match nothing: a renamed test would quietly stop running.
        for test in VERIFY.REAL_MODEL_TESTS:
            bundle, test_class, name = test.split("/")
            # A class can live in a file of another name (MeetingSessionCoordinatorTests is in SpeakerTurnMergingTests.swift).
            sources = [path.read_text() for path in (ROOT / "Tests" / bundle).rglob("*.swift")]
            self.assertTrue(any(f"class {test_class}" in source and f"func {name}(" in source for source in sources), test)

    def test_the_real_model_step_takes_the_kept_models_when_they_are_there(self):
        with tempfile.TemporaryDirectory() as temporary:
            seed = {"PICHI_REGRESSION_HOME_SEED": str(Path(temporary).resolve())}
            # A relative folder is meant from where the gate was started; the step itself runs in the checkout.
            for folder, expected in ((temporary, seed), (os.path.relpath(temporary), seed), (f"{temporary}/missing", {}), ("", {})):
                with self.subTest(folder), patch.dict(os.environ, {"PICHI_SPEECH_MODELS": folder}):
                    receipt, _ = self.run_script([(0, {PASSING: "Passed"}), (0, None), MODELS])
                    self.assertEqual((receipt.calls[0][2], receipt.calls[-1][2]), (VERIFY.NO_MODELS, expected))

    def test_nothing_answers_where_the_main_suite_looks_for_models(self):
        address = VERIFY.NO_MODELS["REGISTRY_URL"]
        self.assertRegex(address, r"^https://127\.0\.0\.1:\d+$")
        with self.assertRaises(ConnectionRefusedError):
            socket.create_connection(("127.0.0.1", int(address.rsplit(":", 1)[1])), timeout=5)

    def test_the_test_that_needs_a_home_without_models_stays_in_the_main_suite(self):
        stale = "FluidDictationIntegrationTests/MeetingRecoveryTests/testDisablingFluidMeetDuringModelPreparationDoesNotStartCapture"
        self.assertNotIn(stale, VERIFY.REAL_MODEL_TESTS)
        self.assertEqual(len(VERIFY.REAL_MODEL_TESTS), len(set(VERIFY.REAL_MODEL_TESTS)))

    def test_no_view_of_a_test_starts_the_download_of_the_speaker_models(self):
        # The app's own downloader knows no other address, so this Swift test is what keeps it out of the main suite (issue 191).
        guard = (ROOT / "Tests/FluidDictationIntegrationTests/Features/Models/HostedSpeakerModelPreparationTests.swift").read_text()
        self.assertIn("func testViewTriggeredPreparationNeitherDownloadsNorHoldsModelAdmission(", guard)

    def test_the_receipt_records_the_step_limit(self):
        with tempfile.TemporaryDirectory() as temporary:
            receipt = VERIFY.Receipt(Path(temporary))
        self.assertEqual(receipt.value["stepLimitSeconds"], VERIFY.STEP_LIMIT_SECONDS)


class StepLimitTests(unittest.TestCase):
    def test_the_default_is_thirty_minutes(self):
        self.assertEqual(VERIFY.step_limit({}), 1800)
        self.assertEqual(VERIFY.step_limit({VERIFY.STEP_LIMIT_ENVIRONMENT: " "}), 1800)

    def test_a_slower_machine_can_ask_for_more_time(self):
        self.assertEqual(VERIFY.step_limit({VERIFY.STEP_LIMIT_ENVIRONMENT: "5400"}), 5400)

    def test_a_wrong_value_is_an_error_and_not_a_silent_default(self):
        for value in ("0", "-5", "ninety", "1.5", "\u00b2"):
            with self.subTest(value=value), self.assertRaises(ValueError):
                VERIFY.step_limit({VERIFY.STEP_LIMIT_ENVIRONMENT: value})


class ProbeTests(unittest.TestCase):
    def test_no_quarantine_runs_the_whole_registry(self):
        command = VERIFY.probe_command(NOTHING, 8)
        self.assertNotIn("--only", command)
        self.assertEqual(command[-2:], ["--jobs", "8"])

    def test_a_quarantined_probe_is_left_out(self):
        name = VERIFY.RUNNER.PROBES[0].name
        command = VERIFY.probe_command(VERIFY.Quarantine(tests=set(), probes={name}), 8)
        self.assertNotIn(name, command)
        self.assertNotIn("update_prompt", command)
        self.assertIn(VERIFY.RUNNER.PROBES[1].name, command)

    def shard(self, quarantine=NOTHING, part="probes-1"):
        return VERIFY.probe_selection(quarantine, part)

    def test_a_shard_is_sorted_by_name_and_the_whole_selection_too(self):
        whole = VERIFY.probe_selection(NOTHING)
        self.assertEqual(whole, sorted(whole))
        for part in ("probes-1", "probes-2"):
            self.assertEqual(self.shard(part=part), sorted(self.shard(part=part)))

    def test_the_two_shards_are_disjoint_and_together_equal_the_whole_selection(self):
        whole = VERIFY.probe_selection(NOTHING)
        first, second = self.shard(part="probes-1"), self.shard(part="probes-2")
        self.assertFalse(set(first) & set(second))
        self.assertEqual(sorted(first + second), whole)
        self.assertEqual(len(whole), len(set(whole)))
        registered = {probe.name for probe in VERIFY.RUNNER.PROBES if not probe.requires_ui}
        self.assertEqual(set(whole), registered)

    def test_the_shards_are_balanced_by_the_measured_seconds_of_the_checked_in_table(self):
        table = VERIFY.read_probe_timings()
        typical = statistics.median(table.values())
        for quarantined in (set(), {VERIFY.RUNNER.PROBES[0].name}, {probe.name for probe in VERIFY.RUNNER.PROBES[:7]}):
            with self.subTest(quarantined=len(quarantined)):
                quarantine = VERIFY.Quarantine(tests=set(), probes=quarantined)
                loads = [sum(table.get(name, typical) for name in self.shard(quarantine, part)) for part in ("probes-1", "probes-2")]
                self.assertLess(abs(loads[0] - loads[1]), 0.02 * sum(loads))

    def test_the_checked_in_table_beats_the_alternating_split_it_replaced(self):
        table = VERIFY.read_probe_timings()
        typical = statistics.median(table.values())
        whole = VERIFY.probe_selection(NOTHING)
        weight = lambda names: sum(table.get(name, typical) for name in names)
        # The split it replaced alternated the probes the table measured; a probe registered later shifts the parity
        # of every name after it, which says nothing about the table.
        replaced = [name for name in whole if name in table]
        alternating = abs(weight(replaced[0::2]) - weight(replaced[1::2]))
        measured = abs(weight(self.shard(part="probes-1")) - weight(self.shard(part="probes-2")))
        self.assertLess(measured, alternating / 10)

    def test_the_checked_in_table_is_valid_and_names_only_registered_probes(self):
        document = json.loads(VERIFY.PROBE_TIMINGS.read_text())
        self.assertEqual(document["version"], 1)
        self.assertTrue(document["date"] and document["source"]["ciRuns"])
        table = VERIFY.read_probe_timings()
        self.assertEqual(sorted(set(table) - {probe.name for probe in VERIFY.RUNNER.PROBES}), [], "stale entries: rebuild the table")
        self.assertGreater(len(table), 0.9 * len(VERIFY.RUNNER.PROBES), "many probes have no measurement: rebuild the table")

    def test_the_split_is_deterministic_and_does_not_depend_on_the_order_of_the_names(self):
        table = {"a": 30.0, "b": 20.0, "c": 20.0, "d": 10.0, "e": 5.0}
        names = ["e", "c", "a", "d", "b", "x"]
        expected = VERIFY.split_probes(names, table)
        self.assertEqual(VERIFY.split_probes(sorted(names), table), expected)
        self.assertEqual(VERIFY.split_probes(list(reversed(names)), table), expected)
        self.assertEqual(VERIFY.split_probes(names, dict(reversed(table.items()))), expected)

    def test_the_split_puts_the_slowest_probe_first_into_the_lighter_half_and_breaks_ties_by_name(self):
        first, second = VERIFY.split_probes(["a", "b", "c", "d", "e"], {"a": 30.0, "b": 20.0, "c": 20.0, "d": 10.0, "e": 5.0})
        self.assertEqual((first, second), (["a", "d", "e"], ["b", "c"]))
        self.assertEqual(VERIFY.split_probes(["b", "a"], {"a": 5.0, "b": 5.0}), (["a"], ["b"]))
        self.assertEqual(VERIFY.split_probes(["d", "b", "c", "a"], {}), (["a", "c"], ["b", "d"]))

    def test_a_probe_without_a_measurement_counts_as_the_median_of_the_table(self):
        table = {"a": 30.0, "b": 20.0, "c": 20.0, "d": 10.0, "e": 5.0}
        names = ["a", "b", "c", "d", "e", "new"]
        self.assertEqual(VERIFY.split_probes(names, table), VERIFY.split_probes(names, {**table, "new": 20.0}))
        first, second = VERIFY.split_probes(names, table)
        self.assertEqual(sorted(first + second), sorted(names))
        self.assertFalse(set(first) & set(second))
        self.assertEqual(sum("new" in half for half in (first, second)), 1)

    def test_an_unmeasured_registered_probe_runs_in_exactly_one_shard(self):
        unknown = VERIFY.probe_selection(NOTHING)[0]
        table = {name: seconds for name, seconds in VERIFY.read_probe_timings().items() if name != unknown}
        halves = [VERIFY.probe_selection(NOTHING, part, table) for part in ("probes-1", "probes-2")]
        self.assertEqual(sum(unknown in half for half in halves), 1)
        self.assertEqual(sorted(halves[0] + halves[1]), VERIFY.probe_selection(NOTHING))

    def test_a_quarantined_probe_runs_in_no_shard_and_the_rest_are_still_balanced(self):
        victim = VERIFY.probe_selection(NOTHING)[3]
        quarantine = VERIFY.Quarantine(tests=set(), probes={victim})
        first, second = self.shard(quarantine, "probes-1"), self.shard(quarantine, "probes-2")
        self.assertNotIn(victim, first + second)
        self.assertEqual(sorted(first + second), [name for name in VERIFY.probe_selection(NOTHING) if name != victim])

    def test_a_table_with_a_bad_number_is_refused(self):
        for bad in (0, -1.5, "7", None, True, float("inf")):
            with self.subTest(bad=bad), tempfile.TemporaryDirectory() as temporary:
                path = Path(temporary) / "probe-timings.json"
                path.write_text(json.dumps({"probes": {"a": 1.0, "b": bad}}, allow_nan=True))
                with self.assertRaises(ValueError):
                    VERIFY.read_probe_timings(path)

    def test_an_opt_in_ui_probe_runs_in_no_shard(self):
        # None is registered now, so the registry gets one here.
        ui = VERIFY.RUNNER.Probe("Tests/run_window_example_tests.py", "python3", requires_ui=True)
        with patch.object(VERIFY.RUNNER, "PROBES", (*VERIFY.RUNNER.PROBES, ui)):
            for part in ("probes", "probes-1", "probes-2"):
                selection = VERIFY.probe_selection(NOTHING, part)
                self.assertTrue(selection, part)
                self.assertNotIn(ui.name, selection, part)

    def test_a_shard_always_names_its_probes_because_no_name_means_every_probe(self):
        for part in ("probes-1", "probes-2"):
            command = VERIFY.probe_command(NOTHING, 8, part)
            named = [command[index + 1] for index, item in enumerate(command) if item == "--only"]
            self.assertEqual(named, self.shard(part=part))
            self.assertEqual(command[:4], ["bash", "scripts/dev/standalone-regression.sh", "--jobs", "8"])

    def test_the_whole_probes_part_is_unchanged_by_the_shards(self):
        self.assertEqual(VERIFY.probe_command(NOTHING, 8), VERIFY.probe_command(NOTHING, 8, "probes"))
        self.assertNotIn("--only", VERIFY.probe_command(NOTHING, 8, "all"))

    def test_the_shard_command_selects_exactly_the_probes_the_runner_lists(self):
        command = VERIFY.probe_command(NOTHING, 2, "probes-2")
        listing = subprocess.run([sys.executable, "-S", str(ROOT / "scripts/dev/standalone-regression.py"), "--list",
                                  *command[command.index("--only"):]], capture_output=True, text=True, check=True).stdout
        self.assertEqual([line.split("\t")[0] for line in listing.splitlines()], self.shard(part="probes-2"))

    def test_failed_probes_are_named(self):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            (directory / "summary.json").write_text(json.dumps({"results": [{"name": "a", "status": "FAIL"}, {"name": "b", "status": "PASS"}]}))
            receipt = VERIFY.Receipt(directory)
            with patch.object(VERIFY, "artifact_directory", return_value=directory):
                VERIFY.name_failed_probes(receipt, {"status": "failed"})
            self.assertEqual(receipt.value["probesFailed"], ["a"])


    def test_the_seconds_of_every_finished_probe_go_into_the_receipt(self):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            rows = [{"name": "b", "status": "PASS", "durationSeconds": 12.34}, {"name": "a", "status": "FAIL", "durationSeconds": 3.0},
                    {"name": "ui", "status": "SKIP", "reason": VERIFY.UI_OPT_IN, "durationSeconds": 0.0},
                    {"name": "gone", "status": "FAIL", "reason": "interrupted", "durationSeconds": 9.0}]
            (directory / "summary.json").write_text(json.dumps({"results": rows}))
            receipt = VERIFY.Receipt(directory)
            with patch.object(VERIFY, "artifact_directory", return_value=directory):
                VERIFY.record_probe_seconds(receipt, {"status": "passed"})
            self.assertEqual(receipt.value["probeSeconds"], {"a": 3.0, "b": 12.3})
            self.assertEqual(list(receipt.value["probeSeconds"]), ["a", "b"])

    def test_a_probe_run_without_a_readable_report_leaves_the_receipt_without_seconds(self):
        with tempfile.TemporaryDirectory() as temporary:
            receipt = VERIFY.Receipt(Path(temporary))
            with patch.object(VERIFY, "artifact_directory", return_value=Path(temporary) / "missing"):
                VERIFY.record_probe_seconds(receipt, {"status": "passed"})
            with patch.object(VERIFY, "artifact_directory", return_value=None):
                VERIFY.record_probe_seconds(receipt, {"status": "passed"})
            self.assertNotIn("probeSeconds", receipt.value)


class ProbeRetryTests(unittest.TestCase):
    def summary(self, rows, interrupted=False):
        directory = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, directory)
        results = [{"name": name, "status": status, **({"reason": reason} if reason else {})} for name, status, reason in rows]
        (directory / "summary.json").write_text(json.dumps({"interrupted": interrupted, "results": results}))
        return directory

    def retry(self, names, first, again=None, status="failed", script=((0, None),)):
        directory = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, directory)
        receipt = FakeReceipt(directory, list(script))
        row = {"name": "probes", "status": status, "exitCode": 1, "seconds": 0, "log": "probes"}
        receipt.value["steps"].append(row)
        if names:
            receipt.value["probesFailed"] = names
        folders = {"probes": first, "probes-retry": again}
        with patch.object(VERIFY, "artifact_directory", side_effect=lambda step, label: folders.get(step["name"])):
            VERIFY.retry_failed_probes(receipt, row)
        return receipt, row

    def test_a_probe_that_passes_alone_on_retry_is_flaky_not_failed(self):
        first = self.summary([("a", "FAIL", None), ("b", "FAIL", None), ("c", "PASS", None), ("ui", "SKIP", VERIFY.UI_OPT_IN)])
        receipt, row = self.retry(["a", "b"], first)
        self.assertEqual(receipt.calls[0][1][-6:], ["--jobs", "1", "--only", "a", "--only", "b"])
        self.assertEqual(row["status"], "passed")
        self.assertIn("flaky: a, b", row["note"])
        self.assertEqual(receipt.value["probesFlaky"], ["a", "b"])
        self.assertNotIn("probesFailed", receipt.value)
        receipt.finish()
        self.assertEqual(receipt.value["result"], "passed")

    def test_a_probe_that_fails_again_keeps_the_gate_red_and_a_mixed_retry_names_both(self):
        first = self.summary([("a", "FAIL", None), ("b", "FAIL", None)])
        again = self.summary([("a", "PASS", None), ("b", "FAIL", None)])
        receipt, row = self.retry(["a", "b"], first, again, script=((1, None),))
        self.assertEqual(row["status"], "failed")
        self.assertEqual(receipt.value["probesFlaky"], ["a"])
        self.assertEqual(receipt.value["probesFailed"], ["b"])
        receipt.finish()
        self.assertEqual(receipt.value["result"], "failed")

    def test_a_probe_run_that_did_not_complete_is_never_retried(self):
        aborted = self.summary([("a", "FAIL", None), ("b", "SKIP", "not run while previous process cleanup is incomplete")])
        runner_error = self.summary([("a", "FAIL", "cleanup failed")])
        interrupted = self.summary([("a", "FAIL", None)], interrupted=True)
        for first in (aborted, runner_error, interrupted, None):
            with self.subTest(first=first):
                receipt, row = self.retry(["a"], first, script=())
                self.assertEqual(receipt.calls, [])
                self.assertEqual(row["status"], "failed")

    def test_many_failures_a_timeout_or_no_names_are_not_retried(self):
        first = self.summary([(name, "FAIL", None) for name in "abcd"])
        for names, status in ((["a", "b", "c", "d"], "failed"), (["a"], "timed out"), ([], "failed")):
            with self.subTest(names=names, status=status):
                receipt, row = self.retry(names, first, status=status, script=())
                self.assertEqual(receipt.calls, [])
                self.assertEqual(row["status"], status)

    def test_the_gate_writes_no_python_bytecode(self):
        with patch.dict(os.environ, {"PYTHONDONTWRITEBYTECODE": ""}), patch.object(VERIFY.sys, "dont_write_bytecode", False):
            VERIFY.hermetic_environment()
            self.assertEqual(os.environ["PYTHONDONTWRITEBYTECODE"], "1")
            self.assertTrue(VERIFY.sys.dont_write_bytecode)


class QuarantineTests(unittest.TestCase):
    def test_entries_split_by_kind(self):
        entries = {"entries": [{"test": f"{BUNDLE}/A/testOne()"}, {"test": "probe:ui_contrast"}]}
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "Tests").mkdir()
            (root / "Tests/quarantine.json").write_text(json.dumps(entries))
            with patch.object(VERIFY, "ROOT", root):
                self.assertEqual(VERIFY.read_quarantine(), VERIFY.Quarantine(tests={f"{BUNDLE}/A/testOne"}, probes={"ui_contrast"}))

    def test_ci_scoped_entry_applies_only_on_the_runner(self):
        entries = {"entries": [{"test": "probe:ui_contrast", "scope": "ci"}, {"test": f"{BUNDLE}/A/testOne()"}]}
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "Tests").mkdir()
            (root / "Tests/quarantine.json").write_text(json.dumps(entries))
            with patch.object(VERIFY, "ROOT", root):
                self.assertEqual(VERIFY.read_quarantine(ci=False), VERIFY.Quarantine(tests={f"{BUNDLE}/A/testOne"}, probes=set()))
                self.assertEqual(VERIFY.read_quarantine(ci=True).probes, {"ui_contrast"})

    def test_the_runner_is_recognized_by_github_actions(self):
        with patch.dict(os.environ, {"GITHUB_ACTIONS": "true"}):
            self.assertTrue(VERIFY.on_ci())
        with patch.dict(os.environ, {"GITHUB_ACTIONS": ""}):
            self.assertFalse(VERIFY.on_ci())

    def test_repository_quarantine_reads(self):
        self.assertIsInstance(VERIFY.read_quarantine(), VERIFY.Quarantine)


class SimulatorTests(unittest.TestCase):
    def test_a_simulator_that_cannot_be_created_is_a_failure(self):
        with tempfile.TemporaryDirectory() as temporary:
            receipt = FakeReceipt(Path(temporary), [])
            with patch.object(VERIFY, "disposable_simulator", side_effect=OSError("no runtime")), contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(VERIFY.run_ios(receipt, NOTHING), {})
            receipt.finish()
            self.assertEqual(receipt.value["result"], "failed")

    def test_a_missing_runtime_is_a_gap_and_not_a_failure(self):
        with tempfile.TemporaryDirectory() as temporary:
            receipt = FakeReceipt(Path(temporary), [])
            with patch.object(VERIFY.subprocess, "check_output", return_value=b'{"runtimes": [{"platform": "iOS", "isAvailable": false}]}'):
                self.assertEqual(VERIFY.run_ios(receipt, NOTHING), {})
            receipt.finish()
            self.assertEqual(receipt.value["result"], "incomplete")
            self.assertEqual(receipt.value["steps"], [])
            self.assertIn("no iOS simulator runtime", receipt.value["skipped"][0]["reason"])

    def test_a_red_step_outranks_a_gap(self):
        with tempfile.TemporaryDirectory() as temporary:
            receipt = FakeReceipt(Path(temporary), [(1, None)])
            receipt.step("check", ["false"])
            receipt.unavailable("ios", "no runtime")
            receipt.finish()
            self.assertEqual(receipt.value["result"], "failed")

    def test_ios_leaves_out_its_own_quarantined_tests(self):
        mobile = f"{VERIFY.MOBILE_BUNDLE}/AClass/testOne"
        with tempfile.TemporaryDirectory() as temporary:
            receipt = FakeReceipt(Path(temporary), [(0, None)])
            with patch.object(VERIFY, "disposable_simulator", return_value="UDID"), \
                    patch.object(VERIFY.subprocess, "run", return_value=subprocess.CompletedProcess([], 0)), \
                    patch.object(VERIFY, "bundle_results", return_value={PASSING: "Passed"}):
                VERIFY.run_ios(receipt, VERIFY.Quarantine(tests={mobile, BROKEN[:-2]}, probes=set()))
            command = receipt.calls[0][1]
            self.assertIn(f"-skip-testing:{mobile}", command)
            self.assertNotIn(f"-skip-testing:{BROKEN[:-2]}", command)

    def test_the_simulator_is_recorded_and_its_deletion_reported(self):
        with tempfile.TemporaryDirectory() as temporary:
            receipt = FakeReceipt(Path(temporary), [(0, None)])
            with patch.object(VERIFY, "disposable_simulator", return_value="UDID"), \
                    patch.object(VERIFY.subprocess, "run", return_value=subprocess.CompletedProcess([], 1)), \
                    patch.object(VERIFY, "bundle_results", return_value=None):
                VERIFY.run_ios(receipt, NOTHING)
            receipt.finish()
            self.assertEqual(receipt.value["simulator"], {"udid": "UDID", "deleted": False})
            self.assertEqual(receipt.value["result"], "failed")
            self.assertIn("simulator UDID was not deleted", "\n".join(VERIFY.summary_lines(self.filled(receipt.value), Path("/tmp/run"))))

    @staticmethod
    def filled(value):
        return {**value, "layer": "L1", "workingTree": "clean", "revision": "a" * 40, "base": "b" * 40, "reason": "r"}


class ReceiptTests(unittest.TestCase):
    def test_step_records_status_log_and_saves_each_time(self):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            receipt = VERIFY.Receipt(directory, layer="L0", revision="a" * 40)
            with contextlib.redirect_stdout(io.StringIO()):
                good = receipt.step("good", ["sh", "-c", "echo hello"])
                bad = receipt.step("bad", ["sh", "-c", "exit 3"])
            self.assertEqual((good["status"], bad["status"], bad["exitCode"]), ("passed", "failed", 3))
            self.assertEqual((directory / "good.log").read_text(), "hello\n")
            saved = json.loads((directory / "receipt.json").read_text())
            self.assertEqual([row["name"] for row in saved["steps"]], ["good", "bad"])
            self.assertEqual(saved["revision"], "a" * 40)
            self.assertEqual(sorted(path.name for path in directory.iterdir()), ["bad.log", "good.log", "receipt.json"])

    def test_steps_run_side_by_side_and_keep_their_own_results(self):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            receipt = VERIFY.Receipt(directory)
            started = time.monotonic()
            with contextlib.redirect_stdout(io.StringIO()):
                slow = receipt.begin("slow", ["sh", "-c", "sleep 1; exit 3"])
                quick = receipt.begin("quick", ["sh", "-c", "sleep 1"])
                rows = receipt.join(slow, quick)
            # One after the other would take at least 2 seconds; the margin absorbs a slow machine's process start.
            self.assertLess(time.monotonic() - started, 1.8)
            self.assertEqual([(row["name"], row["status"]) for row in rows], [("slow", "failed"), ("quick", "passed")])
            self.assertEqual(receipt.running, [])

    def test_waiting_for_text_ends_on_the_text_or_when_the_step_ends(self):
        with tempfile.TemporaryDirectory() as temporary:
            receipt = VERIFY.Receipt(Path(temporary))
            with contextlib.redirect_stdout(io.StringIO()), patch.object(VERIFY, "stop_test_hosts"):
                entry = receipt.begin("writer", ["sh", "-c", "echo ready; sleep 0.6"])
                receipt.wait_for_text(entry, b"ready")
                self.assertIsNone(entry["process"].poll())
                receipt.wait_for_text(entry, b"never")
                self.assertIsNotNone(entry["process"].poll())
                receipt.join(entry)

    def test_a_timed_out_step_leaves_its_neighbour_running_to_the_end(self):
        with tempfile.TemporaryDirectory() as temporary:
            receipt = VERIFY.Receipt(Path(temporary))
            with contextlib.redirect_stdout(io.StringIO()), patch.object(VERIFY, "stop_test_hosts"), \
                    patch.object(VERIFY.RUNNER, "CANCEL_GRACE_SECONDS", 0.3):
                hung = receipt.begin("hung", ["sleep", "30"])
                hung["started"] -= 100
                neighbour = receipt.begin("neighbour", ["sh", "-c", "sleep 0.5"])
                rows = receipt.join(hung, neighbour, limit=50)
            self.assertEqual([row["status"] for row in rows], ["timed out", "passed"])

    def test_a_child_that_ignores_term_still_goes_down(self):
        with tempfile.TemporaryDirectory() as temporary:
            receipt = VERIFY.Receipt(Path(temporary))
            pids = Path(temporary) / "pid"
            script = f"sh -c 'trap \"\" TERM; echo $$ > {pids}; sleep 30' & wait"
            with contextlib.redirect_stdout(io.StringIO()), patch.object(VERIFY.RUNNER, "CANCEL_GRACE_SECONDS", 0.3), \
                    patch.object(VERIFY, "stop_test_hosts"):
                row = receipt.step("hung", ["sh", "-c", script], limit=0.5)
            self.assertEqual(row["status"], "timed out")
            with self.assertRaises(ProcessLookupError):
                os.kill(int(pids.read_text()), 0)
            receipt.finish()
            self.assertEqual(receipt.value["result"], "failed")

    def test_only_hosts_under_the_given_build_path_are_stopped(self):
        listing = (f" 11 {VERIFY.REGRESSION_PRODUCTS}Build/Products/Debug/Pichi Voice Debug.app/Contents/MacOS/Pichi Voice Debug\n"
                   f" 33 {VERIFY.ROOT}/.build/account-session-tests/tests\n"
                   " 22 /Applications/Pichi Voice.app/Contents/MacOS/Pichi Voice\n")
        with patch.object(VERIFY.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, stdout=listing)), \
                patch.object(VERIFY.os, "kill") as kill:
            VERIFY.stop_test_hosts(VERIFY.REGRESSION_PRODUCTS)
        kill.assert_called_once_with(11, signal.SIGKILL)

    def test_stopping_a_step_reaches_only_its_own_hosts(self):
        with patch.object(VERIFY.RUNNER, "stop_process_group") as stop_group, patch.object(VERIFY, "stop_test_hosts") as stop_hosts:
            VERIFY.Receipt.stop({"process": "probes", "hosts": None})
            stop_hosts.assert_not_called()
            VERIFY.Receipt.stop({"process": "xctest", "hosts": "/build/"})
        stop_hosts.assert_called_once_with("/build/")
        self.assertEqual(stop_group.call_count, 2)

    def test_the_probe_runner_gets_time_to_stop_its_probes(self):
        self.assertEqual(VERIFY.RUNNER.CANCEL_GRACE_SECONDS, VERIFY.STEP_STOP_GRACE_SECONDS)

    def test_a_signal_stops_both_steps_and_finishes_the_receipt(self):
        script = f"""
import importlib.machinery, importlib.util, os, signal, sys, threading, time
from pathlib import Path
sys.dont_write_bytecode = True
loader = importlib.machinery.SourceFileLoader("verify", {str(ROOT / "scripts/dev/verify")!r})
spec = importlib.util.spec_from_loader("verify", loader)
verify = importlib.util.module_from_spec(spec)
loader.exec_module(verify)
verify.RUNNER.CANCEL_GRACE_SECONDS = 0.3
root = Path(sys.argv[1])
receipt = verify.Receipt(root)
def send():
    while not ((root / "a.pid").exists() and (root / "b.pid").exists()):
        time.sleep(0.01)
    os.kill(os.getpid(), int(sys.argv[2]))
threading.Thread(target=send, daemon=True).start()
def work():
    a = receipt.begin("a", ["sh", "-c", f"echo $$ > {{root}}/a.pid; sleep 30"])
    b = receipt.begin("b", ["sh", "-c", f"echo $$ > {{root}}/b.pid; sleep 30"])
    receipt.join(a, b)
verify.run_guarded(receipt, work)
"""
        for number in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
            with tempfile.TemporaryDirectory() as temporary:
                completed = subprocess.run([sys.executable, "-B", "-S", "-c", script, temporary, str(int(number))],
                                           capture_output=True, text=True, timeout=30)
                self.assertEqual(completed.returncode, 0, completed.stderr)
                self.assertEqual(json.loads((Path(temporary) / "receipt.json").read_text())["result"], "interrupted", number)
                for name in ("a", "b"):
                    with self.assertRaises(ProcessLookupError):
                        os.kill(int((Path(temporary) / f"{name}.pid").read_text()), 0)

    def test_cleanup_reaches_every_step_even_when_one_stop_fails(self):
        with tempfile.TemporaryDirectory() as temporary:
            receipt = VERIFY.Receipt(Path(temporary))
            first = receipt.begin("first", ["sleep", "30"], hosts="/first/")
            second = receipt.begin("second", ["sleep", "30"])
            real_stop = VERIFY.RUNNER.stop_process_group

            def fail_on_first(process):
                real_stop(process)
                if process is first["process"]:
                    raise OSError("synthetic stop failure")

            with patch.object(VERIFY.RUNNER, "stop_process_group", side_effect=fail_on_first), \
                    patch.object(VERIFY, "stop_test_hosts") as hosts, patch.object(VERIFY.RUNNER, "CANCEL_GRACE_SECONDS", 0.2):
                errors = receipt.stop_running()
            self.assertEqual([str(error) for error in errors], ["synthetic stop failure"])
            hosts.assert_called_once_with("/first/")
            self.assertIsNotNone(second["process"].poll())
            self.assertEqual(receipt.running, [])
            self.assertTrue(first["stream"].closed and second["stream"].closed)

    def test_any_error_still_finishes_the_receipt_as_failed(self):
        with tempfile.TemporaryDirectory() as temporary:
            receipt = VERIFY.Receipt(Path(temporary))

            def work():
                raise KeyError("unexpected shape")

            VERIFY.run_guarded(receipt, work)
            self.assertEqual(receipt.value["result"], "failed")
            self.assertIn("unexpected shape", receipt.value["error"])

    def test_a_step_that_ends_first_keeps_its_own_duration(self):
        with tempfile.TemporaryDirectory() as temporary:
            receipt = VERIFY.Receipt(Path(temporary))
            with contextlib.redirect_stdout(io.StringIO()):
                quick = receipt.begin("quick", ["true"])
                slow = receipt.begin("slow", ["sleep", "1"])
                rows = receipt.join(quick, slow)
            self.assertLess(rows[0]["seconds"], 0.7)
            self.assertGreaterEqual(rows[1]["seconds"], 0.9)

    def test_l0_says_why_each_heavy_step_did_not_run(self):
        with tempfile.TemporaryDirectory() as temporary:
            receipt = FakeReceipt(Path(temporary), [(0, None), (0, None)])
            with patch.object(VERIFY.shutil, "which", return_value="/usr/bin/swiftlint"):
                self.assertIsNone(VERIFY.execute(receipt, "L0", [], "origin/main", 4))
            self.assertEqual([call[0] for call in receipt.calls], ["check", "lint"])
            self.assertEqual([item["name"] for item in receipt.value["skipped"]], list(VERIFY.HEAVY_STEPS))
            self.assertIsNone(receipt.calls[0][2])

    def test_failed_check_stops_a_heavy_layer(self):
        with tempfile.TemporaryDirectory() as temporary:
            receipt = FakeReceipt(Path(temporary), [(1, None)])
            with patch.object(VERIFY.shutil, "which", return_value=None):
                self.assertIsNone(VERIFY.execute(receipt, "L1", ["Sources/A.swift"], "origin/main", 4))
            self.assertEqual([call[0] for call in receipt.calls], ["check"])
            reasons = {item["name"]: item["reason"] for item in receipt.value["skipped"]}
            self.assertIn("swiftlint is not installed", reasons["lint"])
            self.assertIn("repository check failed", reasons["xctest"])

    def test_heavy_layer_without_xcode_is_incomplete_not_green(self):
        with tempfile.TemporaryDirectory() as temporary:
            receipt = FakeReceipt(Path(temporary), [(0, None)])
            with patch.object(VERIFY.shutil, "which", return_value=None):
                self.assertEqual(VERIFY.execute(receipt, "L1", ["Sources/A.swift"], "origin/main", 4), "incomplete")

    def test_heavy_layer_refuses_a_full_disk(self):
        class Usage:
            free = 3 * 2**30
        with tempfile.TemporaryDirectory() as temporary:
            receipt = FakeReceipt(Path(temporary), [(0, None), (0, None)])
            with patch.object(VERIFY.shutil, "which", return_value="/usr/bin/tool"), \
                    patch.object(VERIFY.shutil, "disk_usage", return_value=Usage):
                self.assertEqual(VERIFY.execute(receipt, "L1", ["Sources/A.swift"], "origin/main", 4), "incomplete")
            self.assertIn("only 3 GB free", {item["name"]: item["reason"] for item in receipt.value["skipped"]}["xctest"])

    def test_a_tree_that_moved_during_the_run_proves_nothing(self):
        with tempfile.TemporaryDirectory() as temporary:
            receipt = FakeReceipt(Path(temporary), [(0, None)])
            receipt.step("check", ["true"])
            with patch.object(VERIFY, "tree_fingerprint", return_value="after"), \
                    patch.object(VERIFY, "dirty_paths", return_value=[f"Tests/Out{index}.png" for index in range(7)]):
                VERIFY.finish(receipt, None, "before")
            self.assertEqual(receipt.value["result"], "incomplete")
            reason = {item["name"]: item["reason"] for item in receipt.value["skipped"]}["freeze"]
            self.assertIn("Tests/Out0.png", reason)
            self.assertIn("and 2 more", reason)
            self.assertEqual(len(receipt.value["treeChanges"]), 7)

    def test_dirty_paths_name_changed_and_untracked_files(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            subprocess.run(["git", "init", "-q"], cwd=root, check=True)
            (root / "kept.txt").write_text("one")
            subprocess.run(["git", "add", "kept.txt"], cwd=root, check=True)
            subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "-qm", "c"], cwd=root, check=True)
            self.assertEqual(VERIFY.dirty_paths(root), [])
            (root / "kept.txt").write_text("two")
            (root / "new.txt").write_text("new")
            self.assertEqual(sorted(VERIFY.dirty_paths(root)), ["kept.txt", "new.txt"])

    def test_a_moved_tree_names_only_what_changed_during_the_run(self):
        with tempfile.TemporaryDirectory() as temporary:
            receipt = FakeReceipt(Path(temporary), [(0, None)])
            receipt.step("check", ["true"])
            before = {"Sources/Kept.swift": "same", "Sources/Edited.swift": "old", "Sources/Reverted.swift": "edit"}
            now = {"Sources/Kept.swift": "same", "Sources/Edited.swift": "new", "Tests/New.png": "png"}
            with patch.object(VERIFY, "tree_fingerprint", return_value="after"), \
                    patch.object(VERIFY, "dirty_state", return_value=now):
                VERIFY.finish(receipt, None, "before", before)
            self.assertEqual(receipt.value["result"], "incomplete")
            self.assertEqual(receipt.value["treeChanges"], ["Sources/Edited.swift", "Sources/Reverted.swift", "Tests/New.png"])
            self.assertNotIn("treeChangesTotal", receipt.value)

    def test_dirty_state_tells_an_edit_from_a_file_that_was_already_dirty(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            subprocess.run(["git", "init", "-q"], cwd=root, check=True)
            (root / "kept.txt").write_text("one")
            subprocess.run(["git", "add", "kept.txt"], cwd=root, check=True)
            subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "-qm", "c"], cwd=root, check=True)
            (root / "kept.txt").write_text("two")
            first = VERIFY.dirty_state(root)
            self.assertEqual(first, VERIFY.dirty_state(root))
            (root / "kept.txt").write_text("three")
            self.assertNotEqual(first["kept.txt"], VERIFY.dirty_state(root)["kept.txt"])

    def test_a_base_this_clone_lacks_is_a_clear_error_without_a_receipt(self):
        error = subprocess.CalledProcessError(128, ["git", "merge-base"])
        with patch.object(VERIFY, "changed_paths", side_effect=error), \
                patch.object(sys, "argv", ["verify", "--layer", "L1", "--base", "f" * 40]), \
                contextlib.redirect_stderr(io.StringIO()) as stderr:
            self.assertEqual(VERIFY.main(), 2)
        self.assertIn("cannot compare with " + "f" * 40, stderr.getvalue())

    def test_a_still_tree_finishes_on_the_step_results(self):
        with tempfile.TemporaryDirectory() as temporary:
            receipt = FakeReceipt(Path(temporary), [(0, None)])
            receipt.step("check", ["true"])
            with patch.object(VERIFY, "tree_fingerprint", return_value="same"):
                VERIFY.finish(receipt, None, "same")
            self.assertEqual(receipt.value["result"], "passed")

    def test_missing_lint_is_a_gap_only_when_swift_changed(self):
        for paths, expected in ((["Sources/A.swift"], "incomplete"), (["docs/a.md"], "passed")):
            with tempfile.TemporaryDirectory() as temporary:
                receipt = FakeReceipt(Path(temporary), [(0, None)])
                with patch.object(VERIFY.shutil, "which", return_value=None):
                    receipt.finish(VERIFY.execute(receipt, "L0", paths, "origin/main", 4))
                self.assertEqual(receipt.value["result"], expected, paths)

    def test_a_failed_build_is_named(self):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            (directory / "summary.txt").write_text("Build failed (exit 65); tests were not run.\n")
            row = {"status": "failed"}
            with patch.object(VERIFY, "artifact_directory", return_value=directory), patch.object(VERIFY, "bundle_results", return_value=None):
                self.assertEqual(VERIFY.xctest_results(row), {})
            self.assertEqual(row["note"], "the build failed, so no test ran")

    def test_the_receipt_says_where_the_time_of_a_run_went(self):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            for text, expected in (("Revision: abc\nSeconds for packages: 120\nSeconds for build: 640\nSeconds for tests: 700\n",
                                    {"packages": 120, "build": 640, "tests": 700}), ("Revision: abc\n", {})):
                (directory / "run.txt").write_text(text)
                row = {"status": "passed"}
                with patch.object(VERIFY, "artifact_directory", return_value=directory), \
                        patch.object(VERIFY, "bundle_results", return_value={PASSING: "Passed"}):
                    self.assertEqual(VERIFY.xctest_results(row), {PASSING: "Passed"})
                self.assertEqual(row, {"status": "passed", "secondsFor": expected})

    def test_the_fingerprint_follows_content_and_not_only_status(self):
        def run(*arguments):
            subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@example.invalid", *arguments], cwd=root, check=True, capture_output=True)

        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            run("init", "-q")
            (root / "tracked.txt").write_text("one\n")
            run("add", "tracked.txt")
            run("commit", "-q", "-m", "first")
            clean = VERIFY.tree_fingerprint(root)
            self.assertEqual(VERIFY.tree_fingerprint(root), clean)
            (root / "tracked.txt").write_text("two\n")
            modified = VERIFY.tree_fingerprint(root)
            (root / "tracked.txt").write_text("three\n")
            modified_again = VERIFY.tree_fingerprint(root)
            (root / "new file.txt").write_text("a\n")
            untracked = VERIFY.tree_fingerprint(root)
            (root / "new file.txt").write_text("b\n")
            self.assertEqual(len({clean, modified, modified_again, untracked, VERIFY.tree_fingerprint(root)}), 5)

    def test_summary_names_revision_reason_skips_and_failures(self):
        value = {"layer": "L1", "result": "failed", "seconds": 90.4, "workingTree": "clean", "revision": "a" * 40, "base": "b" * 40,
                 "reason": "Sources/A.swift can change the app", "skipped": [{"name": "ios", "reason": "no mobile"}],
                 "steps": [{"name": "xctest", "status": "failed", "seconds": 61.2, "note": "no readable test report"}],
                 "quarantined": [BROKEN], "testsFailed": [SKIPPED]}
        text = "\n".join(VERIFY.summary_lines(value, Path("/tmp/run")))
        for expected in ("Verify L1: failed in 90 s", "aaaaaaaa (clean)", "bbbbbbbb", "Sources/A.swift can change the app",
                         "failed xctest: 61 s (no readable test report)", "skipped ios: no mobile", BROKEN, SKIPPED, "/tmp/run/receipt.json"):
            self.assertIn(expected, text)


class ExecuteTests(unittest.TestCase):
    def run_layer(self, layer, paths, quarantine=NOTHING, part="all", codes=(0, 0, 0)):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        receipt = FakeReceipt(Path(temporary.name), [(code, None) for code in codes])
        ran = []

        class Usage:
            free = 50 * 2**30

        def ios(_, passed_quarantine):
            ran.append(passed_quarantine)
            return {f"{VERIFY.MOBILE_BUNDLE}/AClass/testOne()": "Failed"}

        with patch.object(VERIFY.shutil, "which", return_value="/usr/bin/tool"), patch.object(VERIFY.shutil, "disk_usage", return_value=Usage), \
                patch.object(VERIFY, "read_quarantine", return_value=quarantine), patch.object(VERIFY, "run_ios", side_effect=ios), \
                patch.object(VERIFY, "run_xctest_and_probes", return_value={PASSING: "Passed", BROKEN: "Failed"}) as xctest, \
                patch.object(VERIFY, "run_vendor") as vendor:
            outcome = VERIFY.execute(receipt, layer, paths, "origin/main", 4, part)
        self.xctest_layers = [call.args[3] for call in xctest.call_args_list]
        self.xctest_parts = [call.args[4] for call in xctest.call_args_list]
        return receipt, outcome, ran, vendor

    def skipped(self, receipt):
        return {item["name"]: item["reason"] for item in receipt.value["skipped"]}

    def test_the_ios_part_runs_the_repository_check_ios_and_vendor_and_checks_its_results(self):
        receipt, outcome, ran, vendor = self.run_layer("L1", ["Sources/Mobile/App.swift"], part="ios")
        self.assertIsNone(outcome)
        self.assertEqual(ran, [NOTHING])
        self.assertEqual(self.xctest_parts, [])
        vendor.assert_called_once()
        self.assertEqual([call[0] for call in receipt.calls], ["check", "skip-policy"])
        record = receipt.directory / "results.json"
        self.assertEqual(set(json.loads(record.read_text())), {f"{VERIFY.MOBILE_BUNDLE}/AClass/testOne()"})
        self.assertNotIn("check", self.skipped(receipt))
        for name in ("lint", "xctest"):
            self.assertEqual(self.skipped(receipt)[name], "runs in the xctest part of the gate")
        self.assertEqual(self.skipped(receipt)["probes"], "runs in the probes-1 and probes-2 parts of the gate")

    def test_the_xctest_part_leaves_probes_and_ios_to_their_own_jobs(self):
        receipt, outcome, ran, vendor = self.run_layer("L1", ["Sources/Mobile/App.swift"], part="xctest")
        self.assertIsNone(outcome)
        self.assertEqual(ran, [])
        self.assertEqual(self.xctest_parts, ["xctest"])
        vendor.assert_not_called()
        self.assertEqual([call[0] for call in receipt.calls], ["lint", "skip-policy"])
        for name in ("check", "ios", "vendor"):
            self.assertEqual(self.skipped(receipt)[name], "runs in the ios part of the gate")
        self.assertEqual(self.skipped(receipt)["probes"], "runs in the probes-1 and probes-2 parts of the gate")

    def test_the_probes_part_runs_no_policy_step_of_its_own(self):
        receipt, outcome, ran, vendor = self.run_layer("L1", ["Sources/Mobile/App.swift"], part="probes")
        self.assertIsNone(outcome)
        self.assertEqual(ran, [])
        self.assertEqual(self.xctest_parts, ["probes"])
        vendor.assert_not_called()
        self.assertEqual(receipt.calls, [])
        self.assertIn("skip-policy", self.skipped(receipt))
        self.assertEqual(self.skipped(receipt)["xctest"], "runs in the xctest part of the gate")

    def test_a_probe_shard_is_the_probes_part_for_every_other_step(self):
        for part in ("probes-1", "probes-2"):
            with self.subTest(part=part):
                receipt, outcome, ran, vendor = self.run_layer("L1", ["Sources/Mobile/App.swift"], part=part)
                self.assertIsNone(outcome)
                self.assertEqual(ran, [])
                self.assertEqual(self.xctest_parts, [part])
                vendor.assert_not_called()
                self.assertEqual(receipt.calls, [])
                self.assertIn("skip-policy", self.skipped(receipt))
                for name in ("lint", "xctest", "xctest-models"):
                    self.assertEqual(self.skipped(receipt)[name], "runs in the xctest part of the gate")
                for name in ("check", "ios", "vendor"):
                    self.assertEqual(self.skipped(receipt)[name], "runs in the ios part of the gate")
                self.assertNotIn("probes", self.skipped(receipt))

    def test_the_other_parts_leave_the_probes_to_the_shards(self):
        for part in ("xctest", "ios"):
            receipt, _, _, _ = self.run_layer("L1", [], part=part)
            self.assertEqual(self.skipped(receipt)["probes"], "runs in the probes-1 and probes-2 parts of the gate")

    def test_the_ci_parts_together_run_every_step_exactly_once(self):
        workflow = (Path(__file__).resolve().parents[1] / ".github/workflows/pichi-ci.yml").read_text()
        parts = re.search(r"\n        part: \[([^\]]+)\]\n", workflow).group(1).split(", ")
        runs = []
        for part in parts:
            receipt, _, ran, vendor = self.run_layer("L1", ["Sources/Mobile/App.swift"], part=part)
            runs += [call[0] for call in receipt.calls if call[0] != "skip-policy"]
            runs += ["ios"] * len(ran) + ["vendor"] * vendor.call_count
            runs += ["probes" if item in VERIFY.PROBE_PARTS else item for item in self.xctest_parts]
        # The XCTest and probes steps run inside run_xctest_and_probes, which is named here by its part.
        self.assertEqual(sorted(runs), ["check", "ios", "lint", "probes", "probes", "vendor", "xctest"])

    def test_a_failed_repository_check_stops_the_ios_part(self):
        receipt, outcome, ran, _ = self.run_layer("L1", ["Sources/Mobile/App.swift"], part="ios", codes=(1,))
        self.assertIsNone(outcome)
        self.assertEqual(ran, [])
        self.assertEqual([call[0] for call in receipt.calls], ["check"])
        self.assertTrue(receipt.failed())
        self.assertEqual(self.skipped(receipt)["ios"], "the repository check failed")

    def test_the_part_names_parse_and_reach_the_receipt(self):
        self.assertEqual(VERIFY.PARTS, ("all", "xctest", "probes", "probes-1", "probes-2", "ios"))
        for part in ("probes-1", "probes-2"):
            with self.subTest(part=part), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                (root / "Fluid.xcodeproj").mkdir()
                (root / "Fluid.xcodeproj/project.pbxproj").write_text("")
                made = []
                real = VERIFY.Receipt

                def make(directory, **facts):
                    made.append(real(directory, **facts))
                    return made[0]

                with patch.object(VERIFY, "ROOT", root), patch.object(VERIFY, "git", return_value="a" * 40 + "\n"), \
                        patch.object(VERIFY, "changed_paths", return_value=("b" * 40, [])), \
                        patch.object(VERIFY, "tree_fingerprint", return_value="tree"), patch.object(VERIFY, "dirty_state", return_value={}), \
                        patch.object(VERIFY, "Receipt", side_effect=make), patch.object(VERIFY, "execute", return_value=None) as execute, \
                        patch.object(sys, "argv", ["verify", "--layer", "L1", "--part", part]), contextlib.redirect_stdout(io.StringIO()):
                    self.assertEqual(VERIFY.main(), 0)
                self.assertEqual(made[0].value["part"], part)
                self.assertEqual(execute.call_args.args[-1], part)
                receipt = json.loads((made[0].directory / "receipt.json").read_text())
                self.assertEqual(receipt["part"], part)

    def test_an_unknown_part_is_refused(self):
        with patch.object(sys, "argv", ["verify", "--part", "probes-3"]), contextlib.redirect_stderr(io.StringIO()), \
                self.assertRaises(SystemExit) as stopped:
            VERIFY.main()
        self.assertEqual(stopped.exception.code, 2)

    def test_the_summary_names_the_shard(self):
        value = {"layer": "L1", "result": "passed", "seconds": 5, "workingTree": "clean", "revision": "a" * 40, "base": "b" * 40,
                 "reason": "requested", "skipped": [], "steps": [], "quarantined": [], "part": "probes-2"}
        self.assertIn("Verify L1 (probes-2 part): passed", "\n".join(VERIFY.summary_lines(value, Path("/tmp/run"))))

    def test_the_layer_reaches_the_test_selection(self):
        for layer in ("L1", "L2"):
            with self.subTest(layer=layer):
                self.run_layer(layer, ["Sources/Fluid/App.swift"])
                self.assertEqual(self.xctest_layers, [layer])

    def test_a_mobile_change_runs_ios_and_all_results_reach_the_policy_check(self):
        receipt, outcome, ran, vendor = self.run_layer("L1", ["Sources/Mobile/App.swift"])
        self.assertIsNone(outcome)
        self.assertEqual(ran, [NOTHING])
        record = receipt.directory / "results.json"
        self.assertEqual(set(json.loads(record.read_text())), {PASSING, BROKEN, f"{VERIFY.MOBILE_BUNDLE}/AClass/testOne()"})
        self.assertEqual(receipt.value["testsFailed"], [BROKEN, f"{VERIFY.MOBILE_BUNDLE}/AClass/testOne()"])
        self.assertEqual([call[0] for call in receipt.calls], ["check", "lint", "skip-policy"])
        self.assertEqual(receipt.calls[-1][1][-3:], ["--results", str(record), "--complete"])
        vendor.assert_called_once()

    def test_a_desktop_change_skips_ios_and_says_why(self):
        receipt, _, ran, _ = self.run_layer("L1", ["Sources/Fluid/ContentView.swift"])
        self.assertEqual(ran, [])
        self.assertEqual({item["name"]: item["reason"] for item in receipt.value["skipped"]}["ios"], "no mobile or shared source changed")

    def test_l2_runs_ios_whatever_changed(self):
        self.assertEqual(len(self.run_layer("L2", [])[2]), 1)

    def test_quarantined_tests_are_listed_in_the_receipt(self):
        receipt, _, _, _ = self.run_layer("L1", [], VERIFY.Quarantine(tests={"Bundle/AClass/testOld"}, probes={"ui_contrast"}))
        self.assertEqual(receipt.value["quarantined"], ["Bundle/AClass/testOld", "probe:ui_contrast"])


class MobileScriptTests(unittest.TestCase):
    def run_script(self, *arguments):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        root = Path(temporary.name)
        (root / "scripts/dev").mkdir(parents=True)
        shutil.copyfile(ROOT / "scripts/dev/mobile.sh", root / "scripts/dev/mobile.sh")
        tools = root / "tools"
        tools.mkdir()
        (tools / "git").write_text("#!/bin/sh\nprintf '%s\\n' /synthetic/.git/worktrees/task\n")
        (tools / "xcodebuild").write_text(f"#!/bin/sh\nprintf '%s\\n' \"$*\" > '{root}/call.txt'\n")
        for tool in tools.iterdir():
            tool.chmod(0o755)
        environment = dict(os.environ, PATH=f"{tools}:{os.environ['PATH']}")
        subprocess.run(["bash", str(root / "scripts/dev/mobile.sh"), *arguments], env=environment, check=True, capture_output=True)
        return (root / "call.txt").read_text().rstrip()

    def test_extra_test_arguments_reach_xcodebuild_before_the_action(self):
        call = self.run_script("test", "-only-testing:Bundle", "-resultBundlePath", "/synthetic/result")
        self.assertTrue(call.endswith(" -only-testing:Bundle -resultBundlePath /synthetic/result test"), call)

    def test_plain_actions_are_unchanged(self):
        self.assertTrue(self.run_script("test").endswith('ALLOWED=YES test'))
        self.assertTrue(self.run_script("build").endswith('ALLOWED=YES build'))


class RegressionLockTests(unittest.TestCase):
    """scripts/dev/macos.sh regression with stub tools: the test phase holds the shared lock and always
    releases it."""

    def run_regression(self, lock, test_exit=0, homes=None):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        root = Path(os.path.realpath(temporary.name))  # the homes root must be its own physical path (/var links to /private/var)
        (root / "scripts/dev").mkdir(parents=True)
        shutil.copyfile(ROOT / "scripts/dev/macos.sh", root / "scripts/dev/macos.sh")
        (root / "scripts/dev/assert-worktree.sh").write_text("exit 0\n")
        (root / "scripts/dev/macos-regression.py").write_text(
            "import sys\nprint('/synthetic/run.xctestrun' if sys.argv[1] == 'configure' else 'summary')\n")
        tools = root / "tools"
        tools.mkdir()
        (tools / "uname").write_text("#!/bin/sh\necho Darwin\n")
        (tools / "git").write_text(f"#!/bin/sh\ncase \"$*\" in\n  'rev-parse --show-toplevel') echo '{root}' ;;\n"
                                   "  'rev-parse HEAD') echo 0123456789abcdef0123456789abcdef01234567 ;;\nesac\n")
        (tools / "xcrun").write_text("#!/bin/sh\necho '{}'\n")
        (tools / "defaults").write_text("#!/bin/sh\nexit 1\n")  # never the real settings of this Mac
        (tools / "xcodebuild").write_text(
            "#!/bin/sh\ncase \" $* \" in\n  *' test-without-building '*)\n"
            f"    cat '{lock}/pid' > '{root}/lock-during-tests.txt' 2>/dev/null || echo none > '{root}/lock-during-tests.txt'\n"
            f"    exit {test_exit} ;;\nesac\n")
        for tool in tools.iterdir():
            tool.chmod(0o755)
        homes = homes or root / "homes"
        environment = dict(os.environ, PATH=f"{tools}:{os.environ['PATH']}", PICHI_REGRESSION_LOCK=str(lock),
                           PICHI_REGRESSION_HOMES=str(homes))
        result = subprocess.run(["bash", str(root / "scripts/dev/macos.sh"), "regression", "-only-testing:Bundle/AClass/testOne"],
                                cwd=root, env=environment, capture_output=True, text=True, timeout=60)
        held = (root / "lock-during-tests.txt").read_text().strip() if (root / "lock-during-tests.txt").exists() else None
        return result, held

    def test_a_stale_lock_is_taken_over_and_released_after_the_tests(self):
        with tempfile.TemporaryDirectory() as temporary:
            lock = Path(temporary) / "regression.lock"
            ended = subprocess.Popen(["true"])
            ended.wait()
            lock.mkdir()
            (lock / "pid").write_text(f"{ended.pid}\n")
            result, held = self.run_regression(lock)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("stale regression lock", result.stderr)
            self.assertNotIn(held, (None, "none", str(ended.pid)))
            self.assertFalse(lock.exists())

    def test_a_failing_test_run_still_releases_the_lock(self):
        with tempfile.TemporaryDirectory() as temporary:
            lock = Path(temporary) / "regression.lock"
            result, held = self.run_regression(lock, test_exit=65)
            self.assertEqual(result.returncode, 65)
            self.assertNotIn(held, (None, "none"))
            self.assertFalse(lock.exists())

    def test_the_home_of_a_killed_run_goes_with_its_stale_lock(self):
        with tempfile.TemporaryDirectory() as temporary:
            lock, homes = Path(temporary) / "regression.lock", Path(os.path.realpath(temporary)) / "homes"
            ended = subprocess.Popen(["true"])
            ended.wait()
            lock.mkdir()
            (lock / "pid").write_text(f"{ended.pid}\n")
            (homes / "killed-run" / "Library").mkdir(parents=True)
            (homes / "killed-run.owner").write_text(f"{ended.pid}\n")
            result, held = self.run_regression(lock, homes=homes)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("stale regression lock", result.stderr)
            self.assertIn("Removing the test home", result.stderr)
            self.assertEqual(list(homes.iterdir()), [])
            self.assertFalse(lock.exists())

    def test_a_failing_test_run_still_removes_its_home(self):
        with tempfile.TemporaryDirectory() as temporary:
            homes = Path(os.path.realpath(temporary)) / "homes"
            result, _ = self.run_regression(Path(temporary) / "regression.lock", test_exit=65, homes=homes)
            self.assertEqual(result.returncode, 65)
            self.assertEqual(list(homes.iterdir()), [])

    def test_the_folder_of_the_lock_is_created(self):
        with tempfile.TemporaryDirectory() as temporary:
            lock = Path(temporary) / "missing" / "folder" / "regression.lock"
            result, held = self.run_regression(lock)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertNotIn(held, (None, "none"))
            self.assertFalse(lock.exists())


class CoverageTests(unittest.TestCase):
    """--coverage measures the XCTest step. A failed summary is named in the receipt and never turns the gate red."""

    def run_xctest(self, coverage, part="xctest"):
        with tempfile.TemporaryDirectory() as temporary:
            receipt = FakeReceipt(Path(temporary), [(0, {PASSING: "Passed"}), (0, None), MODELS])
            receipt.value["revision"] = "a" * 40
            with patch.object(VERIFY, "xctest_results", return_value={PASSING: "Passed"}), \
                    patch.object(VERIFY, "run_real_model_tests", return_value={}), patch.object(VERIFY, "artifact_directory", return_value=None), \
                    patch.object(VERIFY, "record_coverage") as record:
                found = VERIFY.run_xctest_and_probes(receipt, NOTHING, 8, "L1", part, coverage)
            receipt.finish()
            return receipt, found, record

    def test_only_the_xctest_step_gets_the_coverage_switch(self):
        receipt, found, record = self.run_xctest(True)
        self.assertEqual(receipt.calls[0][0:1] + (receipt.calls[0][2],), ("xctest", {**VERIFY.NO_MODELS, "PICHI_REGRESSION_COVERAGE": "1"}))
        record.assert_called_once()
        self.assertEqual(found, {PASSING: "Passed"})
        receipt, _, record = self.run_xctest(True, part="all")
        self.assertEqual({call[0]: call[2] for call in receipt.calls if len(call) == 3 and call[0] != "wait"},
                         {"xctest": {**VERIFY.NO_MODELS, "PICHI_REGRESSION_COVERAGE": "1"}, "probes": None})

    def test_the_real_model_step_gets_the_switch_too_so_the_build_products_are_reused(self):
        with tempfile.TemporaryDirectory() as temporary, patch.object(VERIFY, "artifact_directory", return_value=None):
            for coverage, expected in ((True, {"PICHI_REGRESSION_COVERAGE": "1"}), (False, {})):
                receipt = FakeReceipt(Path(temporary), [MODELS])
                VERIFY.run_real_model_tests(receipt, NOTHING, {"status": "passed"}, coverage)
                self.assertEqual((receipt.calls[0][0], receipt.calls[0][2]), ("xctest-models", expected))
        with tempfile.TemporaryDirectory() as temporary:
            receipt = FakeReceipt(Path(temporary), [(0, {PASSING: "Passed"}), (0, None)])
            with patch.object(VERIFY, "xctest_results", return_value={PASSING: "Passed"}), patch.object(VERIFY, "record_coverage"), \
                    patch.object(VERIFY, "artifact_directory", return_value=None), \
                    patch.object(VERIFY, "run_real_model_tests", return_value={}) as models:
                VERIFY.run_xctest_and_probes(receipt, NOTHING, 8, "L1", "xctest", True)
            self.assertTrue(models.call_args.args[-1])

    def test_without_the_option_nothing_changes(self):
        receipt, _, record = self.run_xctest(False)
        self.assertEqual(receipt.calls[0][2], VERIFY.NO_MODELS)
        record.assert_not_called()
        self.assertNotIn("coverage", receipt.value)

    def test_a_part_without_xctest_measures_nothing(self):
        for part in ("probes-1", "probes-2", "probes"):
            with tempfile.TemporaryDirectory() as temporary:
                receipt = FakeReceipt(Path(temporary), [(0, None)])
                with patch.object(VERIFY, "record_coverage") as record, patch.object(VERIFY, "artifact_directory", return_value=None):
                    VERIFY.run_xctest_and_probes(receipt, NOTHING, 8, "L1", part, True)
                record.assert_not_called()

    def test_the_receipt_says_before_the_step_runs_what_the_coverage_status_is(self):
        self.assertEqual(VERIFY.coverage_entry(False, "xctest"), {"status": "not requested"})
        self.assertEqual(VERIFY.coverage_entry(True, "ios")["status"], "not requested")
        self.assertIn("no XCTest", VERIFY.coverage_entry(True, "probes-1")["reason"])
        for part in ("all", "xctest"):
            entry = VERIFY.coverage_entry(True, part)
            self.assertEqual(entry["status"], "failed")
            self.assertIn("did not run", entry["reason"])

    def test_execute_passes_the_option_on_to_the_xctest_step(self):
        class Usage:
            free = 50 * 2**30

        for coverage in (True, False):
            with tempfile.TemporaryDirectory() as temporary:
                receipt = FakeReceipt(Path(temporary), [(0, None)] * 3)
                with patch.object(VERIFY.shutil, "which", return_value="/usr/bin/tool"), patch.object(VERIFY.shutil, "disk_usage", return_value=Usage), \
                        patch.object(VERIFY, "read_quarantine", return_value=NOTHING), patch.object(VERIFY, "run_vendor"), \
                        patch.object(VERIFY, "run_xctest_and_probes", return_value={PASSING: "Passed"}) as xctest:
                    VERIFY.execute(receipt, "L1", [], "origin/main", 4, "xctest", coverage)
                self.assertEqual(xctest.call_args.args[5], coverage)

    def test_the_command_line_option_reaches_the_receipt_and_the_step(self):
        for arguments, expected, passed in ((["--coverage"], "failed", True), ([], "not requested", False),
                                            (["--part", "probes-1", "--coverage"], "not requested", True)):
            with tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                (root / "Fluid.xcodeproj").mkdir()
                (root / "Fluid.xcodeproj/project.pbxproj").write_text("")
                with patch.object(VERIFY, "ROOT", root), patch.object(VERIFY, "changed_paths", return_value=("b" * 40, [])), \
                        patch.object(VERIFY, "git", return_value="c" * 40), patch.object(VERIFY, "tree_fingerprint", return_value="t"), \
                        patch.object(VERIFY, "dirty_state", return_value={}), patch.object(VERIFY, "execute", return_value=None) as execute, \
                        patch.object(sys, "argv", ["verify", "--layer", "L1", *arguments]), contextlib.redirect_stdout(io.StringIO()):
                    self.assertEqual(VERIFY.main(), 0)
                self.assertEqual(execute.call_args.kwargs["coverage"], passed)
                receipt = json.loads(next((root / ".build/verify").glob("*/receipt.json")).read_text())
                self.assertEqual(receipt["coverage"]["status"], expected, arguments)

    def test_a_measured_run_records_the_paths_and_the_total(self):
        with tempfile.TemporaryDirectory() as temporary:
            temporary = Path(temporary)
            (temporary / "run/tests.xcresult").mkdir(parents=True)
            (temporary / "receipt").mkdir()
            receipt = FakeReceipt(temporary / "receipt", [])
            receipt.value["revision"] = "d" * 40

            def summary(name, command, limit):
                self.assertEqual(name, "coverage")
                self.assertEqual(limit, VERIFY.COVERAGE_SECONDS)
                self.assertEqual(command[:4], ["python3", "-S", "scripts/dev/coverage-summary.py", "--xcresult"])
                self.assertEqual(command[command.index("--revision") + 1], "d" * 40)
                self.assertEqual(command[command.index("--output-dir") + 1], str(receipt.directory))
                (receipt.directory / "coverage.json").write_text(json.dumps({"scopes": [{"functionPercent": 41.5, "linePercent": 38.0}]}))
                (receipt.directory / "coverage.md").write_text("table")
                return 0, False

            with patch.object(VERIFY, "artifact_directory", return_value=temporary / "run"), patch.object(receipt, "run_aside", side_effect=summary):
                VERIFY.record_coverage(receipt, {"log": "x"})
            self.assertEqual(receipt.value["coverage"], {"status": "measured", "json": str(receipt.directory / "coverage.json"),
                                                         "markdown": str(receipt.directory / "coverage.md"),
                                                         "functionPercent": 41.5, "linePercent": 38.0})
            self.assertEqual(json.loads((receipt.directory / "receipt.json").read_text())["coverage"]["status"], "measured")
            text = "\n".join(VERIFY.summary_lines({**receipt.value, "layer": "L1", "result": "passed", "seconds": 1.0, "workingTree": "clean",
                                                   "revision": "d" * 40, "base": "b" * 40, "reason": "x", "steps": [], "skipped": [],
                                                   "quarantined": []}, receipt.directory))
            self.assertIn("coverage measured: functions 41.5%, lines 38.0%", text)

    def failed(self, prepare, run):
        with tempfile.TemporaryDirectory() as temporary:
            temporary = Path(temporary)
            (temporary / "receipt").mkdir()
            receipt = FakeReceipt(temporary / "receipt", [])
            receipt.value["revision"] = "e" * 40
            directory = prepare(temporary)
            with patch.object(VERIFY, "artifact_directory", return_value=directory), patch.object(receipt, "run_aside", side_effect=run):
                VERIFY.record_coverage(receipt, {"log": "x"})
            return receipt.value["coverage"]

    def test_every_way_the_summary_can_fail_is_named_in_the_receipt(self):
        def bundle(temporary):
            (temporary / "run/tests.xcresult").mkdir(parents=True)
            return temporary / "run"

        def exited(name, command, limit):
            (Path(command[command.index("--output-dir") + 1]) / "coverage.log").write_text(
                "noise\ncoverage-summary: the report holds no file under Sources/\n")
            return 1, False

        def hung(name, command, limit):
            return None, True

        def broken(name, command, limit):
            raise OSError("python3 is gone")

        def silent(name, command, limit):
            return 0, False

        cases = (("the XCTest step left no test result bundle", lambda temporary: None, exited),
                 ("the XCTest step left no test result bundle", lambda temporary: temporary / "missing", exited),
                 ("coverage-summary.py exited 1: coverage-summary: the report holds no file under Sources/", bundle, exited),
                 ("ran longer than 900 s and was stopped", bundle, hung), ("python3 is gone", bundle, broken), ("FileNotFoundError", bundle, silent))
        for reason, prepare, run in cases:
            entry = self.failed(prepare, run)
            self.assertEqual(entry["status"], "failed", reason)
            self.assertIn(reason, entry["reason"])

    def test_a_failed_summary_leaves_the_gate_green_and_a_red_gate_red(self):
        for tests_red in (False, True):
            def failing(receipt, row):
                receipt.value["coverage"] = {"status": "failed", "reason": "synthetic"}

            code = 65 if tests_red else 0
            with tempfile.TemporaryDirectory() as temporary:
                receipt = FakeReceipt(Path(temporary), [(code, {PASSING: "Failed" if tests_red else "Passed"}), MODELS])
                with patch.object(VERIFY, "xctest_results", return_value={PASSING: "Failed" if tests_red else "Passed"}), \
                        patch.object(VERIFY, "run_real_model_tests", return_value={}), patch.object(VERIFY, "record_coverage", side_effect=failing):
                    VERIFY.run_xctest_and_probes(receipt, NOTHING, 8, "L1", "xctest", True)
                receipt.finish()
                self.assertEqual(receipt.value["result"], "failed" if tests_red else "passed")
                self.assertEqual(receipt.value["coverage"]["status"], "failed")
                text = "\n".join(VERIFY.summary_lines({**receipt.value, "layer": "L1", "seconds": 1.0, "workingTree": "clean",
                                                       "revision": "e" * 40, "base": "b" * 40, "reason": "x"}, receipt.directory))
                self.assertIn("coverage failed (the gate result is unchanged): synthetic", text)

    def test_an_error_inside_the_summary_never_escapes_into_the_gate(self):
        with tempfile.TemporaryDirectory() as temporary:
            receipt = FakeReceipt(Path(temporary), [])
            with patch.object(VERIFY, "artifact_directory", side_effect=OSError("log is gone")):
                VERIFY.record_coverage(receipt, {"log": "x"})
            self.assertEqual(receipt.value["coverage"]["status"], "failed")
            self.assertIn("log is gone", receipt.value["coverage"]["reason"])

    def test_the_real_script_runs_through_record_coverage_with_a_fake_xcrun(self):
        report = {"targets": [{"name": "t", "files": [{"path": f"{VERIFY.ROOT}/Sources/Fluid/UI/V.swift", "coveredLines": 1, "executableLines": 2,
                                                       "functions": [{"name": "v()", "lineNumber": 1, "executionCount": 1},
                                                                     {"name": "w()", "lineNumber": 5, "executionCount": 0}]}]}]}
        with tempfile.TemporaryDirectory() as temporary:
            temporary = Path(temporary)
            (temporary / "run/tests.xcresult").mkdir(parents=True)
            (temporary / "receipt").mkdir()
            tools = temporary / "tools"
            tools.mkdir()
            fake = tools / "xcrun"
            fake.write_text("#!/bin/sh\ncat \"$FAKE_XCCOV_REPORT\"\n")
            fake.chmod(0o755)
            (temporary / "report.json").write_text(json.dumps(report))
            receipt = VERIFY.Receipt(temporary / "receipt")
            receipt.value["revision"] = "f" * 40
            environment = {"PATH": f"{tools}:{os.environ['PATH']}", "FAKE_XCCOV_REPORT": str(temporary / "report.json")}
            with patch.dict(os.environ, environment), patch.object(VERIFY, "artifact_directory", return_value=temporary / "run"):
                VERIFY.record_coverage(receipt, {"log": "x"})
            self.assertEqual(receipt.value["coverage"]["status"], "measured", receipt.value["coverage"])
            written = json.loads((receipt.directory / "coverage.json").read_text())
            self.assertEqual((written["revision"], written["scopes"][0]["functionsExecuted"], written["scopes"][0]["functionsTotal"]),
                             ("f" * 40, 1, 2))
            self.assertIn("Sources/Fluid/UI", (receipt.directory / "coverage.md").read_text())

    # The summary is an owned process group. These tests use a fake summary command that starts a child of its own, as
    # coverage-summary.py does with xcrun xccov, and check that no process of the tree outlives verify's handling of it.
    FAKE_SUMMARY = """
import os, subprocess, sys, time
folder = sys.argv[sys.argv.index("--output-dir") + 1]
child = subprocess.Popen(["sleep", "60"])
with open(os.path.join(folder, "child.pid"), "w") as stream:
    stream.write(str(child.pid))
with open(os.path.join(folder, "parent.pid"), "w") as stream:
    stream.write(str(os.getpid()))
if os.environ.get("FAKE_SUMMARY_MODE") == "leave":
    with open(os.path.join(folder, "coverage.json"), "w") as stream:
        stream.write('{"scopes": [{"functionPercent": 1.0, "linePercent": 2.0}]}')
    with open(os.path.join(folder, "coverage.md"), "w") as stream:
        stream.write("table")
    sys.exit(0)
time.sleep(60)
"""

    @staticmethod
    def gone(pid):
        for _ in range(100):
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                return True
            time.sleep(0.05)
        return False

    def fake_summary(self, temporary):
        (temporary / "run/tests.xcresult").mkdir(parents=True)
        (temporary / "receipt").mkdir()
        fake = temporary / "fake-summary.py"
        fake.write_text(self.FAKE_SUMMARY)
        return fake

    def test_a_summary_that_runs_too_long_is_stopped_with_its_child_and_recorded_as_failed(self):
        with tempfile.TemporaryDirectory() as temporary:
            temporary = Path(temporary)
            fake = self.fake_summary(temporary)
            receipt = VERIFY.Receipt(temporary / "receipt")
            receipt.value["revision"] = "a" * 40
            with patch.object(VERIFY, "artifact_directory", return_value=temporary / "run"), patch.object(VERIFY, "COVERAGE_SUMMARY", str(fake)), \
                    patch.object(VERIFY, "COVERAGE_SECONDS", 1), patch.object(VERIFY.RUNNER, "CANCEL_GRACE_SECONDS", 0.3), \
                    patch.dict(os.environ, {"FAKE_SUMMARY_MODE": "hang"}):
                VERIFY.record_coverage(receipt, {"log": "x"})
            self.assertEqual(receipt.value["coverage"]["status"], "failed")
            self.assertIn("ran longer than 1 s and was stopped", receipt.value["coverage"]["reason"])
            for name in ("parent", "child"):
                self.assertTrue(self.gone(int((receipt.directory / f"{name}.pid").read_text())), name)
            self.assertEqual((receipt.running, receipt.value["steps"], receipt.failed()), ([], [], False))

    def test_a_summary_that_exits_and_leaves_a_child_behind_does_not_leave_it_running(self):
        with tempfile.TemporaryDirectory() as temporary:
            temporary = Path(temporary)
            fake = self.fake_summary(temporary)
            receipt = VERIFY.Receipt(temporary / "receipt")
            receipt.value["revision"] = "a" * 40
            with patch.object(VERIFY, "artifact_directory", return_value=temporary / "run"), patch.object(VERIFY, "COVERAGE_SUMMARY", str(fake)), \
                    patch.object(VERIFY.RUNNER, "CANCEL_GRACE_SECONDS", 0.3), patch.dict(os.environ, {"FAKE_SUMMARY_MODE": "leave"}):
                VERIFY.record_coverage(receipt, {"log": "x"})
            self.assertEqual(receipt.value["coverage"]["status"], "measured")
            self.assertTrue(self.gone(int((receipt.directory / "child.pid").read_text())))
            self.assertEqual((receipt.running, receipt.value["steps"]), ([], []))

    def test_a_signal_while_the_summary_runs_stops_its_whole_tree_and_still_records_the_coverage_entry(self):
        script = f"""
import importlib.machinery, importlib.util, os, signal, sys, threading, time
from pathlib import Path
sys.dont_write_bytecode = True
loader = importlib.machinery.SourceFileLoader("verify", {str(ROOT / "scripts/dev/verify")!r})
spec = importlib.util.spec_from_loader("verify", loader)
verify = importlib.util.module_from_spec(spec)
loader.exec_module(verify)
verify.RUNNER.CANCEL_GRACE_SECONDS = 0.3
root = Path(sys.argv[1])
receipt = verify.Receipt(root / "receipt")
receipt.value["revision"] = "a" * 40
verify.artifact_directory = lambda row, label: root / "run"
verify.COVERAGE_SUMMARY = str(root / "fake-summary.py")
def send():
    while not ((root / "receipt/child.pid").exists() and (root / "receipt/parent.pid").exists()):
        time.sleep(0.01)
    os.kill(os.getpid(), int(sys.argv[2]))
threading.Thread(target=send, daemon=True).start()
verify.run_guarded(receipt, lambda: verify.record_coverage(receipt, {{"log": "x"}}))
"""
        for number in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
            with tempfile.TemporaryDirectory() as temporary:
                temporary = Path(temporary)
                self.fake_summary(temporary)
                completed = subprocess.run([sys.executable, "-B", "-S", "-c", script, str(temporary), str(int(number))],
                                           capture_output=True, text=True, timeout=30, env={**os.environ, "FAKE_SUMMARY_MODE": "hang"})
                self.assertEqual(completed.returncode, 0, completed.stderr)
                receipt = json.loads((temporary / "receipt/receipt.json").read_text())
                self.assertEqual(receipt["result"], "interrupted", number)
                self.assertEqual(receipt["coverage"]["status"], "failed", number)
                self.assertIn("cancelled", receipt["coverage"]["reason"])
                self.assertEqual(receipt["steps"], [])
                for name in ("parent", "child"):
                    self.assertTrue(self.gone(int((temporary / f"receipt/{name}.pid").read_text())), (number, name))


class ChangedLineGateTests(unittest.TestCase):
    """--coverage with --changed-line-threshold gates the change: under the threshold, and a measurement that is missing
    or failed, turn the gate red. Without the threshold the entry only records."""

    BELOW = {"status": "measured", "threshold": 80, "executable": 10, "covered": 7, "percent": 70.0, "passed": False,
             "notMeasured": ["Sources/Mobile/M.swift"], "filesOmitted": 0,
             "files": [{"path": "Sources/Fluid/A.swift", "executable": 10, "covered": 7, "uncovered": [[8, 9], [12, 12]]}]}

    def record(self, answer, threshold=80, bundle=True, run_aside=None):
        """Run record_changed_line_coverage with a fake script that writes `answer` (a dict, text or None) as its output."""
        with tempfile.TemporaryDirectory() as temporary:
            temporary = Path(temporary)
            (temporary / "run/tests.xcresult").mkdir(parents=True)
            (temporary / "receipt").mkdir()
            receipt = FakeReceipt(temporary / "receipt", [])
            calls = []

            def fake(name, command, limit):
                calls.append((name, command, limit))
                if answer is not None:
                    (receipt.directory / "changed-line-coverage.json").write_text(answer if isinstance(answer, str) else json.dumps(answer))
                return 1, False

            with patch.object(VERIFY, "artifact_directory", return_value=temporary / "run" if bundle else None), \
                    patch.object(receipt, "run_aside", side_effect=run_aside or fake):
                VERIFY.record_changed_line_coverage(receipt, {"log": "x"}, "origin/main", threshold)
            receipt.finish()
            receipt.saved = json.loads((receipt.directory / "receipt.json").read_text())
            return receipt, calls

    def test_the_script_gets_the_base_the_bundle_the_threshold_and_a_limit(self):
        receipt, calls = self.record({**self.BELOW, "passed": True})
        name, command, limit = calls[0]
        self.assertEqual((name, limit), ("changed-line-coverage", VERIFY.CHANGED_LINES_SECONDS))
        self.assertEqual(command[:3], ["python3", "-S", "scripts/dev/changed-line-coverage.py"])
        self.assertEqual(command[command.index("--base") + 1], "origin/main")
        self.assertEqual(command[command.index("--threshold") + 1], "80")
        self.assertTrue(command[command.index("--xcresult") + 1].endswith("tests.xcresult"))
        self.assertEqual(command[command.index("--output") + 1], str(receipt.directory / "changed-line-coverage.json"))
        _, calls = self.record({**self.BELOW}, threshold=None)
        self.assertNotIn("--threshold", calls[0][1])

    def test_a_result_under_the_threshold_turns_the_gate_red_and_names_the_lines(self):
        receipt, _ = self.record(self.BELOW)
        self.assertEqual(receipt.value["result"], "failed")
        step = receipt.value["steps"][0]
        self.assertEqual((step["name"], step["status"]), ("changed-line-coverage", "failed"))
        self.assertIn("7 of 10 changed executable lines covered (70.0%), threshold 80%: not met", step["note"])
        self.assertEqual(receipt.value["changedLineCoverage"]["files"][0]["uncovered"], [[8, 9], [12, 12]])
        self.assertEqual(receipt.saved["changedLineCoverage"]["status"], "measured")
        text = "\n".join(self.summary(receipt))
        self.assertIn("changed lines (the gate fails): 7 of 10", text)
        self.assertIn("Sources/Fluid/A.swift: uncovered lines 8-9, 12", text)
        self.assertIn("not measured (not in the coverage archive): Sources/Mobile/M.swift", text)

    def summary(self, receipt):
        return VERIFY.summary_lines({**receipt.value, "layer": "L1", "seconds": 1.0, "workingTree": "clean", "revision": "e" * 40,
                                     "base": "b" * 40, "reason": "x"}, receipt.directory)

    def test_a_result_that_meets_the_threshold_leaves_the_gate_green(self):
        receipt, _ = self.record({**self.BELOW, "covered": 8, "percent": 80.0, "passed": True})
        self.assertEqual((receipt.value["result"], receipt.value["steps"]), ("passed", []))
        self.assertEqual(receipt.value["changedLineCoverage"]["passed"], True)
        self.assertIn("changed lines: 8 of 10", "\n".join(self.summary(receipt)))

    def test_no_changed_executable_line_passes(self):
        receipt, _ = self.record({"status": "measured", "threshold": 80, "executable": 0, "covered": 0, "percent": None, "passed": True,
                                  "notMeasured": [], "files": [], "filesOmitted": 0})
        self.assertEqual(receipt.value["result"], "passed")
        self.assertIn("no changed executable lines under Sources/", "\n".join(self.summary(receipt)))

    def test_a_change_where_every_file_was_not_measured_says_so(self):
        receipt, _ = self.record({"status": "measured", "threshold": 80, "executable": 0, "covered": 0, "percent": None, "passed": True,
                                  "changedFiles": 1, "notMeasured": ["Sources/Fluid/A.swift"], "files": [], "filesOmitted": 0})
        self.assertEqual(receipt.value["result"], "passed")
        text = "\n".join(self.summary(receipt))
        self.assertIn("the only changed file was not measured", text)
        self.assertNotIn("no changed executable lines", text)

    def test_merged_history_lines_are_named_in_the_headline_and_do_not_fail_the_gate(self):
        receipt, _ = self.record({"status": "measured", "threshold": 80, "executable": 0, "covered": 0, "percent": None, "passed": True,
                                  "changedFiles": 0, "notMeasured": [], "files": [], "filesOmitted": 0, "mergedHistoryLines": 1200,
                                  "mergedHistoryFiles": [{"path": "Sources/Fluid/U.swift", "lines": 1200}], "mergedHistoryFilesOmitted": 4})
        self.assertEqual(receipt.value["result"], "passed")
        self.assertIn("no changed executable lines under Sources/ (1200 changed lines of merged history in 5 files were not gated)",
                      "\n".join(self.summary(receipt)))

    ENGINE = "Sources/Fluid/Services/Meeting/MeetingCaptureEngine.swift"
    HARDWARE = {"status": "measured", "threshold": 80, "executable": 67, "covered": 67, "percent": 100.0, "passed": True, "changedFiles": 17,
                "notMeasured": [], "files": [], "filesOmitted": 0, "mergedHistoryLines": 1488,
                "mergedHistoryFiles": [{"path": "Sources/Fluid/U.swift", "lines": 1488}], "mergedHistoryFilesOmitted": 38, "hardwareBoundLines": 31,
                "hardwareBoundTypes": [{"path": ENGINE, "type": "ScreenCaptureMeetingRuntime", "lines": 8, "ranges": [[1960, 1963], [2032, 2034], [2346, 2346]],
                                        "reason": "Needs Screen Recording."},
                                       {"path": ENGINE, "type": "VoiceProcessingMeetingRuntime", "lines": 23, "ranges": [[4991, 4991], [5290, 5292]],
                                        "rangesOmitted": 4, "reason": "Needs the voice-processing microphone."}],
                "hardwareBoundNotApplied": [{"path": ENGINE, "type": "InRoomMicrophoneCaptureRuntime",
                                             "why": "in Tests/changed-line-hardware-bound.json at the base main but not at HEAD (removed in this change, or the branch is behind the base)"}]}

    def test_hardware_bound_lines_are_named_in_the_headline_and_each_type_and_refused_entry_in_the_log(self):
        receipt, _ = self.record(self.HARDWARE)
        self.assertEqual((receipt.value["result"], receipt.value["steps"]), ("passed", []))
        text = self.summary(receipt)
        self.assertIn("  changed lines: 67 of 67 changed executable lines covered (100.0%), threshold 80%: met (31 changed executable lines in 2 "
                      "hardware-bound types were not gated and no test executes them) (1488 changed lines of merged history in 39 files were not gated)", text)
        start = text.index(next(line for line in text if line.startswith("  changed lines")))
        self.assertEqual(text[start + 1:start + 4], [
            f"    hardware-bound, not gated: {self.ENGINE} ScreenCaptureMeetingRuntime (8 lines: 1960-1963, 2032-2034, 2346)",
            f"    hardware-bound, not gated: {self.ENGINE} VoiceProcessingMeetingRuntime (23 lines: 4991, 5290-5292 and 4 more ranges)",
            f"    hardware-bound entry not applied, its lines are gated: {self.ENGINE} InRoomMicrophoneCaptureRuntime: in "
            "Tests/changed-line-hardware-bound.json at the base main but not at HEAD (removed in this change, or the branch is behind the base)"])
        registry_row = {"path": "Tests/changed-line-hardware-bound.json", "type": None, "why": "the copy at HEAD cannot be read, so no entry applies: x"}
        lines = VERIFY.changed_line_lines({**self.BELOW, "hardwareBoundNotApplied": [registry_row]})
        self.assertIn("    hardware-bound entry not applied, its lines are gated: Tests/changed-line-hardware-bound.json: the copy at HEAD cannot be read, "
                      "so no entry applies: x", lines)

    def test_when_every_gated_line_is_hardware_bound_the_headline_says_nothing_is_left_to_gate(self):
        one = {**self.HARDWARE, "executable": 0, "covered": 0, "percent": None, "changedFiles": 1, "mergedHistoryLines": 0, "mergedHistoryFiles": [],
               "mergedHistoryFilesOmitted": 0, "hardwareBoundLines": 1, "hardwareBoundNotApplied": [],
               "hardwareBoundTypes": [{"path": self.ENGINE, "type": "T", "lines": 1, "ranges": [[9, 9]], "reason": "r"}]}
        expected = "no changed executable lines left to gate under Sources/ (1 changed executable line in 1 hardware-bound type was not gated and no test executes it)"
        self.assertEqual(VERIFY.changed_line_headline(one), expected)
        self.assertEqual(VERIFY.changed_line_headline({**one, "changedFiles": 2, "notMeasured": ["Sources/Mobile/M.swift"]}), expected)
        receipt, _ = self.record(one)
        self.assertEqual(receipt.value["result"], "passed")
        self.assertIn(f"    hardware-bound, not gated: {self.ENGINE} T (1 line: 9)", self.summary(receipt))

    def test_the_hardware_note_does_not_change_whether_the_gate_fails(self):
        notes = {key: self.HARDWARE[key] for key in ("hardwareBoundLines", "hardwareBoundTypes", "hardwareBoundNotApplied")}
        receipt, _ = self.record({**self.BELOW, **notes})
        self.assertEqual(receipt.value["result"], "failed")
        self.assertIn("7 of 10 changed executable lines covered (70.0%), threshold 80%: not met (31 changed executable lines in 2 hardware-bound types",
                      receipt.value["steps"][0]["note"])
        for entry in (self.BELOW, {**self.BELOW, "passed": True}, self.HARDWARE, {"status": "incomplete", "threshold": 80}):
            self.assertEqual(VERIFY.changed_line_gate_failed(entry), VERIFY.changed_line_gate_failed({**entry, **notes}), entry)

    def test_an_entry_without_the_hardware_keys_renders_as_before(self):
        self.assertEqual(VERIFY.hardware_bound_note(self.BELOW), "")
        lines = VERIFY.changed_line_lines(self.BELOW)
        self.assertFalse(any("hardware" in line for line in lines), lines)
        lines = VERIFY.changed_line_lines({**self.BELOW, "hardwareBoundLines": None, "hardwareBoundTypes": None, "hardwareBoundNotApplied": None})
        self.assertEqual(lines, VERIFY.changed_line_lines(self.BELOW))

    def test_without_a_threshold_nothing_fails_not_even_an_incomplete_measurement(self):
        receipt, _ = self.record({**self.BELOW, "threshold": None, "passed": None})
        self.assertEqual((receipt.value["result"], receipt.value["steps"]), ("passed", []))
        receipt, _ = self.record({"status": "incomplete", "threshold": None, "reason": "xccov exited 1"}, threshold=None)
        self.assertEqual((receipt.value["result"], receipt.value["steps"]), ("passed", []))
        receipt, _ = self.record(None, threshold=None, bundle=False)
        self.assertEqual((receipt.value["result"], receipt.value["changedLineCoverage"]["status"]), ("passed", "incomplete"))

    def test_every_way_the_measurement_can_fail_is_incomplete_and_red_with_a_threshold(self):
        def hung(name, command, limit):
            return None, True

        def broken(name, command, limit):
            raise OSError("python3 is gone")

        cases = (("the XCTest step left no test result bundle", None, False, None),
                 ("ran longer than 900 s and was stopped", None, True, hung),
                 ("python3 is gone", None, True, broken),
                 ("exited 1 without a readable result (FileNotFoundError)", None, True, None),
                 ("without a readable result (JSONDecodeError)", "{oops", True, None),
                 ("without a readable result (ValueError)", {"status": "bogus"}, True, None),
                 ("without a readable result (ValueError)", ["not", "an", "object"], True, None),
                 ("xccov exited 1 for Sources/A.swift: boom", {"status": "incomplete", "threshold": 80, "passed": False,
                                                            "reason": "xccov exited 1 for Sources/A.swift: boom"}, True, None))
        for reason, answer, bundle, run_aside in cases:
            receipt, _ = self.record(answer, bundle=bundle, run_aside=run_aside)
            entry = receipt.value["changedLineCoverage"]
            self.assertEqual(entry["status"], "incomplete", reason)
            self.assertIn(reason, entry["reason"])
            self.assertEqual(receipt.value["result"], "failed", reason)
            self.assertEqual(receipt.value["steps"][0]["name"], "changed-line-coverage", reason)
            self.assertIn("incomplete: ", receipt.value["steps"][0]["note"])
            self.assertIn("changed lines (the gate fails): incomplete", "\n".join(self.summary(receipt)))

    def test_an_error_before_the_script_runs_is_incomplete_and_red(self):
        with tempfile.TemporaryDirectory() as temporary:
            receipt = FakeReceipt(Path(temporary), [])
            with patch.object(VERIFY, "artifact_directory", side_effect=OSError("log is gone")):
                VERIFY.record_changed_line_coverage(receipt, {"log": "x"}, "origin/main", 80)
            receipt.finish()
            self.assertEqual(receipt.value["result"], "failed")
            self.assertIn("OSError: log is gone", receipt.value["changedLineCoverage"]["reason"])

    def test_a_cancellation_is_recorded_and_continues(self):
        def interrupted(name, command, limit):
            raise KeyboardInterrupt

        with tempfile.TemporaryDirectory() as temporary:
            temporary = Path(temporary)
            (temporary / "run/tests.xcresult").mkdir(parents=True)
            (temporary / "rc").mkdir()
            receipt = FakeReceipt(temporary / "rc", [])
            with patch.object(VERIFY, "artifact_directory", return_value=temporary / "run"), patch.object(receipt, "run_aside", side_effect=interrupted):
                with self.assertRaises(KeyboardInterrupt):
                    VERIFY.record_changed_line_coverage(receipt, {"log": "x"}, "origin/main", 80)
            self.assertIn("cancelled", receipt.value["changedLineCoverage"]["reason"])

    def test_the_entry_before_the_step_runs(self):
        self.assertEqual(VERIFY.changed_line_entry(False, "xctest", 80), {"status": "not requested"})
        self.assertEqual(VERIFY.changed_line_entry(True, "ios", 80)["status"], "not requested")
        waiting = VERIFY.changed_line_entry(True, "xctest", 80)
        self.assertEqual((waiting["status"], waiting["threshold"], waiting["passed"]), ("incomplete", 80, False))
        self.assertIsNone(VERIFY.changed_line_entry(True, "all")["passed"])
        self.assertTrue(VERIFY.changed_line_gate_failed(waiting))
        self.assertFalse(VERIFY.changed_line_gate_failed(VERIFY.changed_line_entry(True, "all")))
        self.assertFalse(VERIFY.changed_line_gate_failed({"status": "not requested"}))
        self.assertEqual(VERIFY.changed_line_lines({"status": "not requested"}), [])
        self.assertEqual(VERIFY.changed_line_lines({}), [])

    def test_the_xctest_step_records_the_change_with_its_base_and_threshold(self):
        for coverage, part, expected in ((True, "xctest", 1), (False, "xctest", 0), (True, "probes-1", 0)):
            with tempfile.TemporaryDirectory() as temporary:
                script = [(0, {PASSING: "Passed"}), (0, None), MODELS] if part == "xctest" else [(0, None)]
                receipt = FakeReceipt(Path(temporary), script)
                with patch.object(VERIFY, "xctest_results", return_value={PASSING: "Passed"}), patch.object(VERIFY, "record_coverage"), \
                        patch.object(VERIFY, "run_real_model_tests", return_value={}), patch.object(VERIFY, "artifact_directory", return_value=None), \
                        patch.object(VERIFY, "record_changed_line_coverage") as record:
                    VERIFY.run_xctest_and_probes(receipt, NOTHING, 8, "L1", part, coverage, "origin/dev", 80.0)
                self.assertEqual(record.call_count, expected, (coverage, part))
                if expected:
                    self.assertEqual(record.call_args.args[2:], ("origin/dev", 80.0))

    def test_a_gate_that_failed_for_the_change_still_runs_the_later_steps_and_stays_red(self):
        with tempfile.TemporaryDirectory() as temporary:
            receipt = FakeReceipt(Path(temporary), [(0, {PASSING: "Passed"}), MODELS])

            def below(receipt, row, base, threshold):
                receipt.value["changedLineCoverage"] = self.BELOW
                receipt.fail("changed-line-coverage", "7 of 10")

            with patch.object(VERIFY, "xctest_results", return_value={PASSING: "Passed"}), patch.object(VERIFY, "record_coverage"), \
                    patch.object(VERIFY, "run_real_model_tests", return_value={}) as models, patch.object(VERIFY, "record_changed_line_coverage", side_effect=below):
                VERIFY.run_xctest_and_probes(receipt, NOTHING, 8, "L1", "xctest", True, "origin/main", 80)
            receipt.finish()
            self.assertEqual(receipt.value["result"], "failed")
            models.assert_called_once()

    def test_execute_hands_the_base_and_the_threshold_to_the_xctest_step(self):
        class Usage:
            free = 50 * 2**30

        with tempfile.TemporaryDirectory() as temporary:
            receipt = FakeReceipt(Path(temporary), [(0, None)] * 3)
            with patch.object(VERIFY.shutil, "which", return_value="/usr/bin/tool"), patch.object(VERIFY.shutil, "disk_usage", return_value=Usage), \
                    patch.object(VERIFY, "read_quarantine", return_value=NOTHING), patch.object(VERIFY, "run_vendor"), \
                    patch.object(VERIFY, "run_xctest_and_probes", return_value={PASSING: "Passed"}) as xctest:
                VERIFY.execute(receipt, "L1", [], "origin/release", 4, "xctest", True, 80.0)
            self.assertEqual(xctest.call_args.args[5:], (True, "origin/release", 80.0))

    def main_receipt(self, arguments):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "Fluid.xcodeproj").mkdir()
            (root / "Fluid.xcodeproj/project.pbxproj").write_text("")
            with patch.object(VERIFY, "ROOT", root), patch.object(VERIFY, "changed_paths", return_value=("b" * 40, [])), \
                    patch.object(VERIFY, "git", return_value="c" * 40), patch.object(VERIFY, "tree_fingerprint", return_value="t"), \
                    patch.object(VERIFY, "dirty_state", return_value={}), patch.object(VERIFY, "execute", return_value=None) as execute, \
                    patch.object(sys, "argv", ["verify", "--layer", "L1", *arguments]), contextlib.redirect_stdout(io.StringIO()):
                VERIFY.main()
            return execute, json.loads(next((root / ".build/verify").glob("*/receipt.json")).read_text())

    def test_the_command_line_option_reaches_the_step_and_the_receipt(self):
        execute, receipt = self.main_receipt(["--coverage", "--changed-line-threshold", "80"])
        self.assertEqual(execute.call_args.kwargs["threshold"], 80.0)
        self.assertEqual((receipt["changedLineCoverage"]["status"], receipt["changedLineCoverage"]["threshold"]), ("incomplete", 80.0))
        execute, receipt = self.main_receipt(["--coverage"])
        self.assertIsNone(execute.call_args.kwargs["threshold"])
        self.assertIsNone(receipt["changedLineCoverage"]["threshold"])
        execute, receipt = self.main_receipt([])
        self.assertEqual(receipt["changedLineCoverage"], {"status": "not requested"})
        _, receipt = self.main_receipt(["--part", "probes-1", "--coverage", "--changed-line-threshold", "80"])
        self.assertEqual(receipt["changedLineCoverage"]["status"], "not requested")

    def test_a_threshold_without_coverage_or_outside_zero_to_one_hundred_is_a_usage_error(self):
        for arguments in (["--changed-line-threshold", "80"], ["--coverage", "--changed-line-threshold", "101"],
                          ["--coverage", "--changed-line-threshold", "-1"]):
            with patch.object(sys, "argv", ["verify", *arguments]), contextlib.redirect_stderr(io.StringIO()) as error:
                with self.assertRaises(SystemExit) as caught:
                    VERIFY.main()
            self.assertEqual(caught.exception.code, 2, arguments)
            self.assertIn("--changed-line-threshold", error.getvalue())

    def test_the_real_script_runs_as_an_owned_step_through_a_fake_xcrun_and_a_real_repository(self):
        script = ROOT_FOR_TESTS / "scripts/dev/changed-line-coverage.py"
        with tempfile.TemporaryDirectory() as temporary:
            temporary = Path(temporary).resolve()
            repo, tools = temporary / "repo", temporary / "bin"
            repo.mkdir()
            tools.mkdir()
            environment = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t",
                           "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_SYSTEM": "/dev/null"}

            def git(*arguments):
                subprocess.run(["git", *arguments], cwd=repo, env=environment, check=True, capture_output=True)

            (repo / "Sources/Fluid").mkdir(parents=True)
            (repo / "Sources/Fluid/A.swift").write_text("let a = 1\n" * 10)
            git("init", "-q", "-b", "main")
            git("add", "-A")
            git("commit", "-qm", "base")
            git("checkout", "-q", "-b", "feature")
            (repo / "Sources/Fluid/A.swift").write_text("let a = 1\n" * 6 + "let b = 2\n" * 4)
            git("commit", "-qam", "change")
            path = f"{repo}/Sources/Fluid/A.swift"
            lines = [{"line": n, "isExecutable": True, "executionCount": 1 if n == 7 else 0} for n in range(7, 11)]
            (tools / "xcrun").write_text(f"#!/bin/sh\nfor a in \"$@\"; do if [ \"$a\" = --file-list ]; then echo {path}; exit 0; fi; done\n"
                                         f"echo '{json.dumps({path: lines})}'\n")
            (tools / "xcrun").chmod(0o755)
            (temporary / "run/tests.xcresult").mkdir(parents=True)
            (temporary / "receipt").mkdir()
            receipt = VERIFY.Receipt(temporary / "receipt")
            with patch.object(VERIFY, "ROOT", repo), patch.object(VERIFY, "CHANGED_LINES", str(script)), \
                    patch.object(VERIFY, "artifact_directory", return_value=temporary / "run"), \
                    patch.dict(os.environ, {"PATH": f"{tools}:{os.environ['PATH']}"}):
                VERIFY.record_changed_line_coverage(receipt, {"log": "x"}, "main", 80)
            receipt.finish()
            entry = receipt.value["changedLineCoverage"]
            self.assertEqual((entry["status"], entry["executable"], entry["covered"], entry["passed"]), ("measured", 4, 1, False))
            self.assertEqual(entry["files"][0]["uncovered"], [[8, 10]])
            self.assertEqual((receipt.value["result"], receipt.value["steps"][0]["name"]), ("failed", "changed-line-coverage"))
            self.assertTrue((receipt.directory / "changed-line-coverage.log").exists())


if __name__ == "__main__":
    unittest.main()
