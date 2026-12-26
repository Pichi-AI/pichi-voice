"""Portable checks for the simulator-only journey runner."""
import importlib.util
import json
from pathlib import Path
import runpy
import subprocess
import tempfile
import unittest
from unittest.mock import Mock, patch

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("runner", ROOT / "scripts/dev/mobile-journeys.py")
runner = importlib.util.module_from_spec(spec)
spec.loader.exec_module(runner)
verify = runpy.run_path(str(ROOT / "scripts/dev/verify"))


class JourneyTests(unittest.TestCase):
    def test_sets_are_registered_and_no_selector_is_repeated(self):
        fixtures = runpy.run_path(str(ROOT / "scripts/dev/stage-mobile-ui-fixtures.py"))
        seen = set()
        for path in runner.SUITES.values():
            for sets, tests in runner.journeys(ROOT / "Tests/Fixtures" / path):
                fixtures["expand"](sets)
                self.assertTrue(seen.isdisjoint(tests))
                seen.update(tests)
        self.assertIn("MobileSavedPlaybackUITests/testAudioOnlyExportShowsOnlyTheRecordingAndReopens", seen)

    def test_invalid_or_empty_selection_stops_before_creating_a_device(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "cases"
            for bad in ["", "# none", "=MobileListeningUITests", "a=One/test\n", "=MobileABUITests/testOne\n=MobileABUITests/testOne"]:
                path.write_text(bad)
                with self.assertRaises(ValueError):
                    list(runner.journeys(path))

    def test_a_green_exit_cannot_hide_missing_or_skipped_cases(self):
        tests = ["MobileOneUITests/testA", "MobileOneUITests/testB"]
        a, b = [f"{runner.TARGET}/{name}()" for name in tests]
        self.assertEqual(runner.check_results(tests, {a: "Passed", b: "Passed"}), [])
        self.assertEqual(runner.check_results(tests, {a: "Skipped"}), [a + " Skipped", b + " missing"])
        self.assertEqual(len(runner.check_results(tests, None)), 2)

    def test_simulator_family_is_selected_explicitly(self):
        devices = [{"identifier": f"device-{family}", "productFamily": family} for family in ["iPhone", "iPad"]]
        listing = {"runtimes": [{"platform": "iOS", "isAvailable": True, "version": "26.0",
                                "supportedDeviceTypes": devices, "identifier": "runtime"}]}
        with patch.object(subprocess, "check_output", side_effect=[json.dumps(listing), "owned\n"]) as command:
            self.assertEqual(verify["disposable_simulator"]("test", "iPad"), "owned")
            self.assertEqual(command.call_args.args[0][-2:], ["device-iPad", "runtime"])

    def test_failed_build_still_removes_its_own_simulator_and_records_failure_to_delete(self):
        with tempfile.TemporaryDirectory() as folder:
            receipt = verify["Receipt"](Path(folder), simulators=[])
            receipt.step = Mock(return_value={"status": "failed"})
            commands = {**verify, "disposable_simulator": Mock(return_value="owned")}
            with patch.object(subprocess, "run", return_value=subprocess.CompletedProcess([], 1)) as command:
                runner.execute(receipt, commands, None, ["iPhone"], [])
            self.assertEqual([call.args[0][-2:] for call in command.call_args_list], [["shutdown", "owned"], ["delete", "owned"]])
            self.assertFalse(receipt.value["simulators"][0]["deleted"])
            self.assertTrue(receipt.failed())

    def test_only_staged_journey_runs_with_its_own_fixture(self):
        with tempfile.TemporaryDirectory() as folder:
            receipt = verify["Receipt"](Path(folder), revision="123")
            receipt.step = Mock(side_effect=[{"status": "passed"}, {"status": "passed"}])
            selector = "MobileListeningUITests/testListen"
            fixtures = Mock()
            fixtures.__file__ = "stage.py"
            fixtures.runner_variables.return_value = (["TEST_RUNNER_PICHI_LISTENING_FIXTURE_STAGED=1"], [])
            report = {**verify, "report_results": lambda *_: {f"{runner.TARGET}/{selector}()": "Passed"}}
            with patch.object(subprocess, "check_output", return_value="box") as sim:
                runner.run_group(receipt, report, fixtures, "owned", "iPhone", 2, ["listening"],
                                 [selector], Path(folder), "fresh.xctestrun")
            self.assertEqual(sim.call_args_list[0].args[0][-3:], ["uninstall", "owned", runner.APP])
            stage, test = receipt.step.call_args_list
            self.assertEqual(stage.args[1][-4:], ["--container", "box", "--set", "listening"])
            self.assertIn("-only-testing:" + runner.TARGET + "/" + selector, test.args[1])
            self.assertEqual(test.args[2]["TEST_RUNNER_PICHI_LISTENING_FIXTURE_STAGED"], "1")


if __name__ == "__main__":
    unittest.main()
