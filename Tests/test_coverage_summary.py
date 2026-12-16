"""Portable regressions for scripts/dev/coverage-summary.py. They read a synthetic xccov report and never call xcrun."""
import importlib.machinery
import importlib.util
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import types
import unittest
from unittest.mock import patch
import contextlib

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/dev/coverage-summary.py"
LOADER = importlib.machinery.SourceFileLoader("coverage_summary", str(SCRIPT))
SPEC = importlib.util.spec_from_loader("coverage_summary", LOADER)
SUMMARY = importlib.util.module_from_spec(SPEC)
LOADER.exec_module(SUMMARY)
VERIFY_LOADER = importlib.machinery.SourceFileLoader("verify", str(ROOT / "scripts/dev/verify"))
VERIFY_SPEC = importlib.util.spec_from_loader("verify", VERIFY_LOADER)
VERIFY = importlib.util.module_from_spec(VERIFY_SPEC)
VERIFY_LOADER.exec_module(VERIFY)
REPO = "/work/repo"


def function(name, line, count):
    return {"name": name, "lineNumber": line, "executionCount": count, "coveredLines": 1 if count else 0, "executableLines": 1}


def source(path, covered, executable, *functions):
    return {"path": f"{REPO}/{path}", "coveredLines": covered, "executableLines": executable, "functions": list(functions)}


def report(*targets):
    return {"targets": [{"name": f"target{index}", "files": files} for index, files in enumerate(targets)]}


def row(summary, scope):
    return next(item for item in summary["scopes"] if item["scope"] == scope)


def summarize(value):
    return SUMMARY.summarize(value, REPO, "0123456789abcdef", "2026-12-02T10:00:00Z", "tests.xcresult")


# One synthetic run: two areas with fixed scopes, two service folders, a file directly in Services, a Tests file and a package.
RUN = report([
    source("Sources/Fluid/Account/A.swift", 3, 4, function("a()", 10, 2), function("b()", 20, 0)),
    source("Sources/Fluid/Persistence/P.swift", 5, 5, function("p()", 1, 7)),
    source("Sources/Fluid/UI/V.swift", 0, 6, function("v()", 1, 0), function("w()", 9, 0)),
    source("Sources/Fluid/Services/Meeting/M.swift", 8, 10, function("m()", 3, 1), function("n()", 30, 0)),
    source("Sources/Fluid/Services/Meeting/Deep/D.swift", 2, 2, function("d()", 4, 5)),
    source("Sources/Fluid/Services/Loose.swift", 1, 2, function("l()", 2, 0)),
    source("Tests/ATests.swift", 9, 9, function("testIt()", 1, 1)),
    {"path": f"{REPO}/.build/SourcePackages/checkouts/Dep/Sources/Dep/Dep.swift", "coveredLines": 4, "executableLines": 4,
     "functions": [function("dep()", 1, 1)]},
])


class ScopeTests(unittest.TestCase):
    def test_every_scope_counts_its_own_sources_and_the_total_counts_all_of_them(self):
        summary = summarize(RUN)
        self.assertEqual([item["scope"] for item in summary["scopes"]][0], "Sources (all)")
        expected = {
            "Sources (all)": (9, 4),
            "Sources/Fluid/Account": (2, 1),
            "Sources/Fluid/Persistence": (1, 1),
            "Sources/Fluid/UI": (2, 0),
            "Sources/Fluid/Services/Meeting": (3, 2),
            "Sources/Fluid/Services/(files in the folder itself)": (1, 0),
        }
        self.assertEqual({item["scope"]: (item["functionsTotal"], item["functionsExecuted"]) for item in summary["scopes"]}, expected)

    def test_files_outside_sources_are_ignored_even_when_they_have_a_sources_folder_inside(self):
        total = row(summarize(RUN), "Sources (all)")
        self.assertEqual(total["functionsTotal"], 9)
        self.assertEqual(total["linesExecutable"], 4 + 5 + 6 + 10 + 2 + 2)

    def test_scopes_are_ordered_by_size_then_name_after_the_total(self):
        names = [item["scope"] for item in summarize(RUN)["scopes"]]
        self.assertEqual(names[1], "Sources/Fluid/Services/Meeting")
        self.assertEqual(names[2:4], ["Sources/Fluid/Account", "Sources/Fluid/UI"])

    def test_paths_are_made_relative_through_a_resolved_root_too(self):
        with tempfile.TemporaryDirectory() as temporary:
            real = str(Path(temporary).resolve())
            value = report([{"path": f"{real}/Sources/Fluid/UI/V.swift", "coveredLines": 1, "executableLines": 1,
                             "functions": [function("v()", 1, 1)]}])
            summary = SUMMARY.summarize(value, str(Path(temporary)))
            self.assertEqual(row(summary, "Sources/Fluid/UI")["functionsTotal"], 1)


class FunctionTests(unittest.TestCase):
    def test_a_function_is_identified_by_file_line_and_name_and_duplicates_count_once(self):
        two_targets = report(
            [source("Sources/Fluid/UI/V.swift", 1, 2, function("v()", 5, 0), function("v()", 5, 0))],
            [source("Sources/Fluid/UI/V.swift", 2, 2, function("v()", 5, 3))])
        total = row(summarize(two_targets), "Sources (all)")
        self.assertEqual((total["functionsTotal"], total["functionsExecuted"]), (1, 1))

    def test_one_entry_with_executions_makes_every_function_of_that_line_executed(self):
        value = report([source("Sources/Fluid/UI/V.swift", 1, 1, function("getter", 5, 0), function("setter", 5, 4))])
        total = row(summarize(value), "Sources (all)")
        self.assertEqual((total["functionsTotal"], total["functionsExecuted"]), (2, 2))

    def test_the_same_name_on_another_line_or_in_another_file_is_another_function(self):
        value = report([source("Sources/Fluid/UI/V.swift", 1, 2, function("v()", 5, 1), function("v()", 8, 0)),
                        source("Sources/Fluid/UI/W.swift", 1, 2, function("v()", 5, 0))])
        total = row(summarize(value), "Sources (all)")
        self.assertEqual((total["functionsTotal"], total["functionsExecuted"]), (3, 1))

    def test_lines_of_a_file_reported_by_two_targets_use_the_larger_report_once(self):
        value = report([source("Sources/Fluid/UI/V.swift", 1, 2, function("v()", 5, 1))],
                       [source("Sources/Fluid/UI/V.swift", 4, 6, function("v()", 5, 1))])
        total = row(summarize(value), "Sources (all)")
        self.assertEqual((total["linesCovered"], total["linesExecutable"]), (4, 6))

    def test_equal_executable_lines_keep_the_larger_covered_count_in_either_order(self):
        few = [source("Sources/Fluid/UI/V.swift", 2, 6, function("v()", 5, 1))]
        many = [source("Sources/Fluid/UI/V.swift", 5, 6, function("v()", 5, 1))]
        for targets in ((few, many), (many, few)):
            total = row(summarize(report(*targets)), "Sources (all)")
            self.assertEqual((total["linesCovered"], total["linesExecutable"]), (5, 6))

    def test_the_larger_executable_count_wins_in_either_order_whatever_the_covered_counts(self):
        small = [source("Sources/Fluid/UI/V.swift", 3, 3, function("v()", 5, 1))]
        large = [source("Sources/Fluid/UI/V.swift", 2, 8, function("v()", 5, 1))]
        for targets in ((small, large), (large, small)):
            total = row(summarize(report(*targets)), "Sources (all)")
            self.assertEqual((total["linesCovered"], total["linesExecutable"]), (2, 8))


class PercentTests(unittest.TestCase):
    def test_percentages_round_to_one_decimal(self):
        summary = summarize(RUN)
        self.assertEqual(row(summary, "Sources (all)")["functionPercent"], 44.4)
        self.assertEqual(row(summary, "Sources (all)")["linePercent"], round(100 * 19 / 29, 1))
        self.assertEqual(row(summary, "Sources/Fluid/Account")["functionPercent"], 50.0)
        self.assertEqual(row(summary, "Sources/Fluid/UI")["linePercent"], 0.0)

    def test_an_empty_scope_has_no_percent_instead_of_a_division_error(self):
        value = report([source("Sources/Fluid/UI/V.swift", 0, 0)])
        self.assertIsNone(row(summarize(value), "Sources (all)")["functionPercent"])
        self.assertIsNone(row(summarize(value), "Sources (all)")["linePercent"])
        self.assertIn("| - |", SUMMARY.render_markdown(summarize(value)))


class OutputTests(unittest.TestCase):
    def test_the_json_holds_revision_time_rows_and_the_definition(self):
        summary = summarize(RUN)
        self.assertEqual((summary["version"], summary["revision"], summary["collected"]), (1, "0123456789abcdef", "2026-12-02T10:00:00Z"))
        self.assertIn("(file, line, name)", summary["definition"])
        self.assertEqual(set(summary["scopes"][0]), {"scope", "functionsTotal", "functionsExecuted", "functionPercent",
                                                      "linesExecutable", "linesCovered", "linePercent"})

    def test_the_markdown_is_a_table_with_a_short_revision_and_the_definition(self):
        text = SUMMARY.render_markdown(summarize(RUN))
        self.assertIn("no threshold", text)
        self.assertIn("`01234567`", text)
        header = next(line for line in text.splitlines() if line.startswith("| Scope |"))
        total = next(line for line in text.splitlines() if line.startswith("| Sources (all) |"))
        self.assertEqual([cell.strip() for cell in header.strip("|").split("|")],
                         ["Scope", "Functions executed", "Function coverage", "Lines covered", "Line coverage"])
        # Each header names what its column holds: counts "N of M", then the percent of those counts.
        values = [cell.strip() for cell in total.strip("|").split("|")]
        self.assertRegex(values[1], r"^\d[\d,]* of \d[\d,]*$")
        self.assertTrue(values[2].endswith("%") and values[4].endswith("%"))
        self.assertRegex(values[3], r"^\d[\d,]* of \d[\d,]*$")
        self.assertEqual(values[1:], ["4 of 9", "44.4%", "19 of 29", "65.5%"])
        self.assertIn("| Sources (all) | 4 of 9 | 44.4% | 19 of 29 | 65.5% |", text)
        self.assertIn("| Sources/Fluid/Account | 1 of 2 | 50.0% | 3 of 4 | 75.0% |", text)
        self.assertIn("Definition: Only files under Sources/ count.", text)
        self.assertNotIn("\u2014", text)

    def test_the_markdown_cuts_long_service_lists_and_says_where_the_rest_is(self):
        files = [source(f"Sources/Fluid/Services/S{index:02d}/F.swift", 1, 1, function("f()", 1, 1)) for index in range(20)]
        text = SUMMARY.render_markdown(summarize(report(files)))
        self.assertEqual(text.count("| Sources/Fluid/Services/S"), SUMMARY.MARKDOWN_SERVICE_ROWS)
        self.assertIn("5 smaller service folders are in coverage.json", text)

    def test_main_writes_both_files_from_a_saved_report(self):
        with tempfile.TemporaryDirectory() as temporary:
            saved = Path(temporary) / "xccov.json"
            saved.write_text(json.dumps(RUN))
            out = Path(temporary) / "out"
            output = io.StringIO()
            with contextlib.redirect_stdout(output):
                code = SUMMARY.main(["--xccov-json", str(saved), "--output-dir", str(out), "--revision", "abc",
                                     "--repo-root", REPO, "--collected", "2026-12-02T10:00:00Z"])
            self.assertEqual(code, 0)
            written = json.loads((out / "coverage.json").read_text())
            self.assertEqual((written["revision"], written["source"]), ("abc", "xccov.json"))
            self.assertEqual(written["scopes"][0]["functionsTotal"], 9)
            self.assertTrue((out / "coverage.md").read_text().startswith("### XCTest coverage"))
            self.assertIn("4 of 9 functions executed", output.getvalue())

    def test_the_script_runs_with_python_s_and_without_xcrun(self):
        with tempfile.TemporaryDirectory() as temporary:
            saved = Path(temporary) / "xccov.json"
            saved.write_text(json.dumps(RUN))
            done = subprocess.run([sys.executable, "-B", "-S", str(SCRIPT), "--xccov-json", str(saved), "--output-dir", temporary,
                                   "--repo-root", REPO], capture_output=True, text=True, cwd=ROOT)
            self.assertEqual(done.returncode, 0, done.stderr)
            self.assertTrue((Path(temporary) / "coverage.json").is_file())


class MalformedInputTests(unittest.TestCase):
    def fails(self, value, message):
        with self.assertRaises(SUMMARY.CoverageError) as caught:
            summarize(value)
        self.assertIn(message, str(caught.exception))

    def run_main(self, arguments):
        errors = io.StringIO()
        with contextlib.redirect_stderr(errors):
            code = SUMMARY.main(arguments)
        return code, errors.getvalue()

    def test_a_report_that_is_not_an_xccov_report_is_named(self):
        self.fails([], "no list named targets")
        self.fails({"targets": "x"}, "no list named targets")
        self.fails({"targets": [{"name": "t", "files": [{"coveredLines": 1}]}]}, "has no path")
        self.fails({"targets": [{"name": "t", "files": "x"}]}, "no list named files")

    def test_a_wrong_number_names_the_field_and_the_file(self):
        bad = source("Sources/Fluid/UI/V.swift", 1, 1, {"name": "v()", "lineNumber": "5", "executionCount": 1})
        self.fails(report([bad]), "lineNumber of Sources/Fluid/UI/V.swift")
        self.fails(report([source("Sources/Fluid/UI/V.swift", -1, 1)]), "coveredLines")
        self.fails(report([source("Sources/Fluid/UI/V.swift", True, 1)]), "coveredLines")

    def test_a_run_without_sources_says_that_coverage_may_be_off(self):
        self.fails(report([source("Tests/ATests.swift", 1, 1, function("t()", 1, 1))]), "was code coverage enabled")
        self.fails({"targets": []}, "was code coverage enabled")

    def test_main_reports_invalid_json_a_missing_file_and_a_missing_bundle_without_a_traceback(self):
        with tempfile.TemporaryDirectory() as temporary:
            broken = Path(temporary) / "broken.json"
            broken.write_text("{not json")
            code, message = self.run_main(["--xccov-json", str(broken), "--output-dir", temporary])
            self.assertEqual(code, 1)
            self.assertIn("coverage-summary:", message)
            self.assertIn("is not valid JSON", message)
            code, message = self.run_main(["--xccov-json", str(Path(temporary) / "none.json"), "--output-dir", temporary])
            self.assertEqual((code, "cannot read" in message), (1, True))
            code, message = self.run_main(["--xcresult", str(Path(temporary) / "none.xcresult"), "--output-dir", temporary])
            self.assertEqual((code, "does not exist" in message), (1, True))
            self.assertFalse((Path(temporary) / "coverage.json").exists())

    def test_xccov_that_fails_is_reported_with_its_first_message(self):
        with tempfile.TemporaryDirectory() as temporary:
            bundle = Path(temporary) / "tests.xcresult"
            bundle.mkdir()
            failed = subprocess.CompletedProcess([], 1, stdout="", stderr="Error: no coverage data\nmore\n")
            with patch.object(SUMMARY.subprocess, "run", return_value=failed):
                code, message = self.run_main(["--xcresult", str(bundle), "--output-dir", temporary])
            self.assertEqual(code, 1)
            self.assertIn("(exit 1): Error: no coverage data", message)
            with patch.object(SUMMARY.subprocess, "run", side_effect=OSError("xcrun missing")):
                code, message = self.run_main(["--xcresult", str(bundle), "--output-dir", temporary])
            self.assertEqual((code, "xcrun missing" in message), (1, True))

    def test_xccov_output_that_is_not_json_is_reported(self):
        with tempfile.TemporaryDirectory() as temporary:
            bundle = Path(temporary) / "tests.xcresult"
            bundle.mkdir()
            garbage = subprocess.CompletedProcess([], 0, stdout="<html>", stderr="")
            with patch.object(SUMMARY.subprocess, "run", return_value=garbage):
                code, message = self.run_main(["--xcresult", str(bundle), "--output-dir", temporary])
            self.assertEqual((code, "is not valid JSON" in message), (1, True))

    def test_an_xcresult_is_read_through_xccov_view_report_json(self):
        with tempfile.TemporaryDirectory() as temporary:
            bundle = Path(temporary) / "tests.xcresult"
            bundle.mkdir()
            done = subprocess.CompletedProcess([], 0, stdout=json.dumps(RUN), stderr="")
            with patch.object(SUMMARY.subprocess, "run", return_value=done) as called:
                code, _ = self.run_main(["--xcresult", str(bundle), "--output-dir", temporary, "--repo-root", REPO])
            self.assertEqual(code, 0)
            self.assertEqual(called.call_args.args[0], ["xcrun", "xccov", "view", "--report", "--json", str(bundle)])


class PublishTests(unittest.TestCase):
    """--publish-from is the CI step that publishes what verify recorded. It reads the receipt keys of verify's
    record_coverage and never fails the job."""

    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.verify = Path(self.directory.name) / "verify"
        self.target = Path(self.directory.name) / "published"
        self.summary = Path(self.directory.name) / "step-summary.md"
        self.verify.mkdir()
        self.clock = 1_000_000

    def receipt(self, name, coverage, files=("coverage.json", "coverage.md"), raw=None, age=None):
        folder = self.verify / name
        folder.mkdir()
        for file in files:
            (folder / file).write_text(f"{name} {file}\n")
        path = folder / "receipt.json"
        path.write_text(raw if raw is not None else json.dumps({"version": 1, "coverage": coverage}))
        self.clock += 10 if age is None else age
        os.utime(path, (self.clock, self.clock))
        return folder

    def publish(self, *extra, summary=True):
        output = io.StringIO()
        arguments = ["--publish-from", str(self.verify), "--publish-to", str(self.target), *extra]
        if summary and "--summary" not in extra:
            arguments += ["--summary", str(self.summary)]
        with contextlib.redirect_stdout(output):
            code = SUMMARY.main(arguments)
        return code, output.getvalue().splitlines()

    def written(self):
        return self.summary.read_text() if self.summary.exists() else ""

    def test_a_measured_run_copies_the_json_and_appends_the_markdown_to_the_summary(self):
        self.receipt("run", {"status": "measured"})
        code, lines = self.publish()
        self.assertEqual(code, 0)
        self.assertEqual(lines, ["Coverage measured; the report is in the job summary and the coverage artifact."])
        self.assertEqual((self.target / "coverage.json").read_text(), "run coverage.json\n")
        self.assertEqual(self.written(), "run coverage.md\n\n")

    def test_the_markdown_is_appended_to_a_summary_that_already_has_text(self):
        self.summary.write_text("earlier\n")
        self.receipt("run", {"status": "measured"})
        self.publish()
        self.assertEqual(self.written(), "earlier\nrun coverage.md\n\n")

    def test_a_failed_run_warns_with_the_reason_and_notes_it_in_the_summary(self):
        self.receipt("run", {"status": "failed", "reason": "the XCTest step left no test result bundle"})
        code, lines = self.publish()
        self.assertEqual((code, lines), (0, ["::warning title=Coverage report failed::the XCTest step left no test result bundle"]))
        self.assertEqual(self.written(), "### XCTest coverage: failed\n\nNo coverage report this time (the test result of the gate is "
                                         "not affected): the XCTest step left no test result bundle\n\n")
        self.assertFalse((self.target / "coverage.json").exists())

    def test_a_failed_run_without_a_reason_says_so(self):
        self.receipt("run", {"status": "failed"})
        _, lines = self.publish()
        self.assertEqual(lines, ["::warning title=Coverage report failed::no reason recorded"])

    def test_a_run_that_was_not_requested_prints_one_line_and_writes_nothing(self):
        self.receipt("run", {"status": "not requested"})
        code, lines = self.publish()
        self.assertEqual((code, lines), (0, ["Coverage: not requested."]))
        self.assertEqual(self.written(), "")
        self.assertFalse((self.target / "coverage.json").exists())

    def test_a_receipt_without_a_coverage_entry_says_no_entry(self):
        self.receipt("run", None, raw=json.dumps({"version": 1}))
        self.assertEqual(self.publish(), (0, ["Coverage: no entry."]))

    def test_no_receipt_is_reported_and_the_target_folder_exists_for_the_upload(self):
        self.assertEqual(self.publish(), (0, ["Coverage: no receipt."]))
        self.assertTrue(self.target.is_dir())
        self.assertEqual(self.written(), "")
        missing = Path(self.directory.name) / "nothing-here"
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            code = SUMMARY.main(["--publish-from", str(missing), "--publish-to", str(self.target)])
        self.assertEqual((code, output.getvalue()), (0, "Coverage: no receipt.\n"))

    def test_only_the_newest_receipt_by_modification_time_counts(self):
        # Names sort the other way round than the times: the newest receipt is the one named first.
        self.receipt("b-old", {"status": "failed", "reason": "old"}, age=10)
        self.receipt("a-new", {"status": "measured"}, age=500)
        self.receipt("c-older", {"status": "failed", "reason": "older"}, age=-1000)
        code, lines = self.publish()
        self.assertEqual((code, len(lines)), (0, 1))
        self.assertEqual((self.target / "coverage.json").read_text(), "a-new coverage.json\n")
        self.assertEqual(self.written(), "a-new coverage.md\n\n")

    def test_an_unreadable_receipt_is_reported_and_does_not_fail_the_job(self):
        for raw in ("{not json", "[]", "null", json.dumps({"coverage": ["measured"]})):
            with self.subTest(raw=raw):
                folder = self.receipt("run", None, raw=raw)
                code, lines = self.publish()
                self.assertEqual(code, 0)
                self.assertEqual(len(lines), 1)
                self.assertTrue(lines[0].startswith("::warning title=Coverage report failed::the receipt "), lines)
                self.assertIn("failed", self.written())
                shutil.rmtree(folder)
                self.summary.unlink(missing_ok=True)

    def test_a_measured_receipt_whose_files_are_gone_is_a_warning_not_a_crash(self):
        self.receipt("run", {"status": "measured"}, files=("coverage.json",))
        code, lines = self.publish()
        self.assertEqual(code, 0)
        self.assertTrue(lines[0].startswith("::warning title=Coverage report failed::the receipt says measured"), lines)
        self.assertIn("### XCTest coverage: failed", self.written())

    def test_a_summary_that_cannot_be_written_does_not_fail_the_job(self):
        self.receipt("run", {"status": "failed", "reason": "r"})
        code, lines = self.publish("--summary", str(Path(self.directory.name) / "no-such-folder" / "summary.md"))
        self.assertEqual(code, 0)
        self.assertEqual(lines[0], "::warning title=Coverage report failed::r")
        self.assertTrue(lines[1].startswith("Coverage: cannot write the job summary"), lines)

    def test_the_summary_file_comes_from_the_environment_unless_a_path_is_given(self):
        self.receipt("run", {"status": "measured"})
        with patch.dict(os.environ, {"GITHUB_STEP_SUMMARY": str(self.summary)}):
            self.publish(summary=False)
        self.assertEqual(self.written(), "run coverage.md\n\n")
        explicit = Path(self.directory.name) / "explicit.md"
        with patch.dict(os.environ, {"GITHUB_STEP_SUMMARY": str(self.summary)}):
            self.publish("--summary", str(explicit))
        self.assertEqual(explicit.read_text(), "run coverage.md\n\n")
        self.assertEqual(self.written(), "run coverage.md\n\n")

    def test_without_any_summary_file_the_json_is_still_published(self):
        self.receipt("run", {"status": "measured"})
        environment = {key: value for key, value in os.environ.items() if key != "GITHUB_STEP_SUMMARY"}
        with patch.dict(os.environ, environment, clear=True):
            code, _ = self.publish(summary=False)
        self.assertEqual(code, 0)
        self.assertTrue((self.target / "coverage.json").is_file())

    def test_an_unexpected_error_in_publishing_is_a_warning_with_exit_code_0(self):
        with patch.object(SUMMARY, "publish", side_effect=RuntimeError("boom")):
            code, lines = self.publish()
        self.assertEqual((code, lines), (0, ["::warning title=Coverage report failed::coverage publishing error: RuntimeError: boom"]))

    def test_publish_from_without_a_target_is_a_warning_with_exit_code_0(self):
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            code = SUMMARY.main(["--publish-from", str(self.verify)])
        self.assertEqual(code, 0)
        self.assertIn("--publish-from needs --publish-to", output.getvalue())

    def test_the_script_publishes_with_python_s_and_without_xcrun(self):
        self.receipt("run", {"status": "measured"})
        done = subprocess.run([sys.executable, "-B", "-S", str(SCRIPT), "--publish-from", str(self.verify), "--publish-to", str(self.target)],
                              capture_output=True, text=True, cwd=ROOT, env={**os.environ, "GITHUB_STEP_SUMMARY": str(self.summary)})
        self.assertEqual((done.returncode, done.stderr), (0, ""))
        self.assertIn("Coverage measured", done.stdout)
        self.assertTrue((self.target / "coverage.json").is_file())
        self.assertEqual(self.written(), "run coverage.md\n\n")

    def test_the_receipt_keys_are_the_ones_verify_records_beside_coverage_json_and_markdown(self):
        # verify's record_coverage writes the entry and both files; publishing must read exactly what it wrote.
        run = Path(self.directory.name) / "run"
        (run / "tests.xcresult").mkdir(parents=True)
        folder = self.verify / "gate"
        folder.mkdir()
        receipt = VERIFY.Receipt(folder, revision="e" * 40)

        def summarize_through_the_script(name, command, limit):
            arguments = command[3:]
            if arguments[0] == "--xcresult":
                saved = Path(self.directory.name) / "xccov.json"
                saved.write_text(json.dumps(RUN))
                arguments = ["--xccov-json", str(saved), *arguments[2:]]
            with contextlib.redirect_stdout(io.StringIO()):
                code = SUMMARY.main([*arguments, "--repo-root", REPO])
            return code, False

        with patch.object(VERIFY, "artifact_directory", return_value=run), patch.object(receipt, "run_aside", side_effect=summarize_through_the_script):
            VERIFY.record_coverage(receipt, {"log": "x"})
        entry = json.loads((folder / "receipt.json").read_text())["coverage"]
        self.assertEqual(entry["status"], "measured")
        self.assertEqual((Path(entry["json"]).name, Path(entry["markdown"]).name), ("coverage.json", "coverage.md"))
        self.assertEqual((Path(entry["json"]).parent, Path(entry["markdown"]).parent), (folder, folder))
        code, lines = self.publish()
        self.assertEqual((code, len(lines)), (0, 1))
        self.assertIn("Coverage measured", lines[0])
        self.assertEqual(json.loads((self.target / "coverage.json").read_text())["revision"], "e" * 40)
        self.assertTrue(self.written().startswith("### XCTest coverage"))

    def test_a_failed_record_coverage_entry_reaches_the_warning_with_its_reason(self):
        folder = self.verify / "gate"
        folder.mkdir()
        receipt = VERIFY.Receipt(folder, revision="e" * 40)
        with patch.object(VERIFY, "artifact_directory", return_value=None):
            VERIFY.record_coverage(receipt, {"log": "x"})
        _, lines = self.publish()
        self.assertEqual(lines, ["::warning title=Coverage report failed::the XCTest step left no test result bundle"])

    CHANGED = {"status": "measured", "base": "origin/main", "mergeBase": "0123456789abcdef", "threshold": 80, "executable": 10, "covered": 7,
               "percent": 70.0, "passed": False, "notMeasured": ["Sources/Mobile/M.swift"], "filesOmitted": 0,
               "files": [{"path": "Sources/Fluid/A.swift", "executable": 10, "covered": 7, "uncovered": [[8, 9], [12, 12]], "uncoveredOmitted": 3}]}

    def changed(self, entry, coverage=None, **extra):
        folder = self.receipt("run", coverage or {"status": "measured"}, raw=json.dumps(
            {"version": 1, "coverage": coverage or {"status": "measured"}, "changedLineCoverage": entry}), **extra)
        (folder / "changed-line-coverage.json").write_text(json.dumps(entry))
        return folder

    def test_a_failed_gate_is_an_error_annotation_and_a_section_with_the_ranges(self):
        self.changed(self.CHANGED)
        code, lines = self.publish()
        self.assertEqual(code, 0)
        self.assertEqual(lines[0], "Coverage measured; the report is in the job summary and the coverage artifact.")
        self.assertTrue(lines[1].startswith("::error title=Changed-line coverage below the threshold::7 of 10 changed executable lines covered (70.0%), threshold 80%: not met"))
        text = self.written()
        self.assertIn("### Changed lines (gate: 80% of the executable changed lines)", text)
        self.assertIn("**The gate fails.** 7 of 10 changed executable lines covered (70.0%), threshold 80%: not met.", text)
        self.assertIn("| `Sources/Fluid/A.swift` | 10 | 7 | 8-9, 12 and 3 more ranges |", text)
        self.assertIn("Not measured (not in the coverage archive, for example not compiled into the macOS tests), so not gated: `Sources/Mobile/M.swift`", text)
        self.assertIn("merge base `01234567`", text)
        self.assertEqual(json.loads((self.target / "changed-line-coverage.json").read_text())["covered"], 7)

    def test_a_met_gate_is_a_plain_line_and_a_section_without_a_failure_note(self):
        self.changed({**self.CHANGED, "covered": 8, "percent": 80.0, "passed": True, "files": []})
        _, lines = self.publish()
        self.assertEqual(lines[1], "Changed lines: 8 of 10 changed executable lines covered (80.0%), threshold 80%: met.")
        self.assertNotIn("The gate fails", self.written())
        self.assertNotIn("| File |", self.written())

    def test_an_incomplete_measurement_with_a_threshold_is_an_error_with_its_reason(self):
        self.changed({"status": "incomplete", "threshold": 80, "passed": False, "reason": "xccov exited 1 for Sources/A.swift: boom",
                      "base": "origin/main", "mergeBase": None, "notMeasured": [], "files": []})
        _, lines = self.publish()
        self.assertEqual(lines[1], "::error title=Changed-line coverage incomplete::the measurement is incomplete: xccov exited 1 for Sources/A.swift: boom")
        self.assertIn("**The gate fails.** The measurement is incomplete: xccov exited 1 for Sources/A.swift: boom.", self.written())

    def test_a_recording_without_a_threshold_never_annotates_an_error(self):
        for entry in ({**self.CHANGED, "threshold": None, "passed": None},
                      {"status": "incomplete", "threshold": None, "reason": "no bundle", "files": [], "notMeasured": []}):
            self.summary.unlink(missing_ok=True)
            shutil.rmtree(self.verify / "run", ignore_errors=True)
            self.changed(entry)
            _, lines = self.publish()
            self.assertFalse(any("::error" in line for line in lines), lines)
            self.assertIn("### Changed lines (recorded, no threshold)", self.written())

    def test_no_changed_executable_lines_is_said_so(self):
        self.changed({"status": "measured", "threshold": 80, "executable": 0, "covered": 0, "percent": None, "passed": True, "files": [], "notMeasured": []})
        _, lines = self.publish()
        self.assertEqual(lines[1], "Changed lines: no changed executable lines under Sources/.")

    def test_a_change_where_every_file_was_not_measured_says_so_instead_of_no_executable_lines(self):
        self.changed({"status": "measured", "threshold": 80, "executable": 0, "covered": 0, "percent": None, "passed": True, "changedFiles": 2,
                      "files": [], "notMeasured": ["Sources/Fluid/A.swift", "Sources/Fluid/B.swift"]})
        _, lines = self.publish()
        self.assertEqual(lines[1], "Changed lines: all 2 changed files were not measured (not in the coverage archive), nothing was gated.")

    def test_merged_history_lines_are_named_in_the_headline_and_the_section(self):
        self.changed({"status": "measured", "threshold": 80, "executable": 4, "covered": 4, "percent": 100.0, "passed": True, "changedFiles": 1,
                      "files": [], "notMeasured": [], "mergedHistoryLines": 900, "mergedHistoryFilesOmitted": 0,
                      "mergedHistoryFiles": [{"path": "Sources/Fluid/U.swift", "lines": 700}, {"path": "Sources/Fluid/V.swift", "lines": 200}]})
        _, lines = self.publish()
        self.assertIn("900 changed lines of merged history in 2 files were not gated", lines[1])
        self.assertIn("`Sources/Fluid/U.swift` (700), `Sources/Fluid/V.swift` (200)", self.written())
        self.assertNotIn("::error", "\n".join(lines))

    ENGINE = "Sources/Fluid/Services/Meeting/MeetingCaptureEngine.swift"
    HARDWARE = {"status": "measured", "base": "origin/main", "mergeBase": "0123456789abcdef", "threshold": 80, "executable": 67, "covered": 67,
                "percent": 100.0, "passed": True, "changedFiles": 17, "notMeasured": [], "files": [], "filesOmitted": 0, "hardwareBoundLines": 31,
                "hardwareBoundTypes": [{"path": ENGINE, "type": "ScreenCaptureMeetingRuntime", "lines": 8, "ranges": [[1960, 1963], [2032, 2034], [2346, 2346]],
                                        "reason": "Needs Screen Recording."},
                                       {"path": ENGINE, "type": "VoiceProcessingMeetingRuntime", "lines": 23, "ranges": [[4991, 4991]], "rangesOmitted": 6,
                                        "reason": "Needs the voice-processing microphone."}],
                "hardwareBoundNotApplied": [{"path": ENGINE, "type": "InRoomMicrophoneCaptureRuntime",
                                             "why": "not in Tests/changed-line-hardware-bound.json at the base origin/main yet"},
                                            {"path": "Tests/changed-line-hardware-bound.json", "type": None, "why": "the copy at HEAD cannot be read"}]}

    def test_hardware_bound_lines_are_a_notice_a_headline_note_and_a_paragraph_per_type(self):
        self.changed(self.HARDWARE)
        code, lines = self.publish()
        self.assertEqual(code, 0)
        self.assertEqual(lines[1:], [
            "Changed lines: 67 of 67 changed executable lines covered (100.0%), threshold 80%: met "
            "(31 changed executable lines in 2 hardware-bound types were not gated and no test executes them).",
            "::notice title=Changed lines not gated (hardware-bound)::31 changed executable lines in 2 hardware-bound types were not gated and no test "
            "executes them. The types are listed in Tests/changed-line-hardware-bound.json, and the job summary names them with their lines."])
        text = self.written()
        self.assertIn("Hardware-bound types (listed in `Tests/changed-line-hardware-bound.json`): their changed executable lines were not gated, "
                      "and no test executes them.\n\n"
                      f"- `{self.ENGINE}` `ScreenCaptureMeetingRuntime`: 8 lines (1960-1963, 2032-2034, 2346). Needs Screen Recording.\n"
                      f"- `{self.ENGINE}` `VoiceProcessingMeetingRuntime`: 23 lines (4991 and 6 more ranges). Needs the voice-processing microphone.\n", text)
        self.assertIn("Entries of `Tests/changed-line-hardware-bound.json` that were not applied, so their changed lines were gated:\n\n"
                      f"- `{self.ENGINE}` `InRoomMicrophoneCaptureRuntime`: not in Tests/changed-line-hardware-bound.json at the base origin/main yet\n"
                      "- `Tests/changed-line-hardware-bound.json`: the copy at HEAD cannot be read\n", text)
        self.assertLess(text.index("Hardware-bound types"), text.index("Base `origin/main`"))

    def test_a_failed_gate_with_hardware_bound_lines_is_both_an_error_and_a_notice_and_the_job_still_exits_0(self):
        self.changed({**self.HARDWARE, "executable": 10, "covered": 7, "percent": 70.0, "passed": False})
        code, lines = self.publish()
        self.assertEqual(code, 0)
        self.assertTrue(lines[1].startswith("::error title=Changed-line coverage below the threshold::7 of 10 changed executable lines covered (70.0%), "
                                            "threshold 80%: not met (31 changed executable lines in 2 hardware-bound types"), lines)
        self.assertTrue(lines[2].startswith("::notice title=Changed lines not gated (hardware-bound)::31 changed"), lines)

    def test_when_every_gated_line_is_hardware_bound_the_headline_says_nothing_is_left_to_gate(self):
        self.changed({**self.HARDWARE, "executable": 0, "covered": 0, "percent": None, "changedFiles": 2, "notMeasured": ["Sources/Mobile/M.swift"],
                      "hardwareBoundLines": 1, "hardwareBoundNotApplied": [],
                      "hardwareBoundTypes": [{"path": self.ENGINE, "type": "T", "lines": 1, "ranges": [[9, 9]], "reason": "r"}]})
        _, lines = self.publish()
        self.assertEqual(lines[1], "Changed lines: no changed executable lines left to gate under Sources/ "
                                   "(1 changed executable line in 1 hardware-bound type was not gated and no test executes it).")
        self.assertIn(f"- `{self.ENGINE}` `T`: 1 line (9). r", self.written())

    def test_an_entry_without_the_hardware_keys_has_no_notice_and_no_paragraph(self):
        self.changed({**self.CHANGED, "covered": 8, "percent": 80.0, "passed": True})
        _, lines = self.publish()
        self.assertFalse(any("::notice" in line for line in lines), lines)
        self.assertNotIn("Hardware-bound", self.written())
        self.assertEqual(SUMMARY.render_changed_lines(self.CHANGED),
                         SUMMARY.render_changed_lines({**self.CHANGED, "hardwareBoundLines": 0, "hardwareBoundTypes": [], "hardwareBoundNotApplied": []}))
        for broken in ({"hardwareBoundTypes": "x", "hardwareBoundNotApplied": ["x"]}, {"hardwareBoundLines": "many", "hardwareBoundTypes": None}):
            shutil.rmtree(self.verify / "run", ignore_errors=True)
            self.changed({**self.CHANGED, **broken})
            self.assertEqual(self.publish()[0], 0, broken)

    def test_the_three_headlines_say_the_same_for_the_same_entry(self):
        loader = importlib.machinery.SourceFileLoader("changed_line_coverage", str(ROOT / "scripts/dev/changed-line-coverage.py"))
        script = importlib.util.module_from_spec(importlib.util.spec_from_loader("changed_line_coverage", loader))
        loader.exec_module(script)
        one = {"path": self.ENGINE, "type": "T", "lines": 1, "ranges": [[9, 9]], "reason": "r"}
        base = {"status": "measured", "threshold": 80, "executable": 4, "covered": 3, "percent": 75.0, "passed": False, "changedFiles": 2,
                "notMeasured": [], "files": [], "mergedHistoryLines": 12, "mergedHistoryFiles": [{"path": "Sources/Fluid/U.swift", "lines": 12}]}
        for entry in (base, {**base, "hardwareBoundLines": 1, "hardwareBoundTypes": [one]}, self.HARDWARE,
                      {**base, "executable": 0, "covered": 0, "percent": None, "passed": True, "hardwareBoundLines": 3, "hardwareBoundTypes": [one, one]},
                      {**base, "executable": 0, "covered": 0, "percent": None, "passed": True, "notMeasured": ["Sources/Mobile/M.swift"],
                       "hardwareBoundLines": 1, "hardwareBoundTypes": [one]}):
            headline = script.describe(entry)
            self.assertEqual(VERIFY.changed_line_headline(entry), headline)
            self.assertEqual(SUMMARY.changed_lines_headline(entry), headline)
            self.assertEqual(script.hardware_note(entry), VERIFY.hardware_bound_note(entry))
            self.assertEqual(script.hardware_note(entry), SUMMARY.hardware_bound_note(entry))

    def test_the_changed_lines_are_published_even_when_the_whole_tree_report_failed(self):
        self.changed(self.CHANGED, coverage={"status": "failed", "reason": "no data"})
        _, lines = self.publish()
        self.assertEqual(lines[0], "::warning title=Coverage report failed::no data")
        self.assertTrue(lines[1].startswith("::error title=Changed-line coverage below the threshold"))
        self.assertIn("### XCTest coverage: failed", self.written())
        self.assertIn("### Changed lines", self.written())

    def test_a_receipt_without_the_entry_or_with_nothing_requested_prints_and_writes_nothing_more(self):
        self.receipt("a", {"status": "measured"})
        self.assertEqual(len(self.publish()[1]), 1)
        self.summary.unlink()
        shutil.rmtree(self.verify / "a")
        self.changed({"status": "not requested"})
        self.assertEqual(len(self.publish()[1]), 1)
        self.assertNotIn("Changed lines", self.written())

    def test_a_malformed_entry_is_a_warning_at_most_and_never_fails_the_job(self):
        for entry in ("text", ["list"], {"status": "measured", "files": "x", "executable": "many"}):
            shutil.rmtree(self.verify / "run", ignore_errors=True)
            self.receipt("run", {"status": "measured"}, raw=json.dumps({"version": 1, "coverage": {"status": "measured"}, "changedLineCoverage": entry}))
            code, _ = self.publish()
            self.assertEqual(code, 0, entry)

    def test_the_receipt_keys_are_the_ones_verify_records_for_the_changed_lines(self):
        # verify's record_changed_line_coverage writes the entry and the json; publishing must read exactly what it wrote.
        folder = self.verify / "gate"
        folder.mkdir()
        receipt = VERIFY.Receipt(folder, revision="e" * 40)
        run = Path(self.directory.name) / "run"
        (run / "tests.xcresult").mkdir(parents=True)

        def script(name, command, limit):
            (folder / "changed-line-coverage.json").write_text(json.dumps(self.CHANGED))
            return 1, False

        with patch.object(VERIFY, "artifact_directory", return_value=run), patch.object(receipt, "run_aside", side_effect=script), \
                contextlib.redirect_stdout(io.StringIO()):
            VERIFY.record_changed_line_coverage(receipt, {"log": "x"}, "origin/main", 80)
        self.assertEqual(receipt.value["result"], "running")
        _, lines = self.publish()
        self.assertTrue(any(line.startswith("::error title=Changed-line coverage below the threshold") for line in lines), lines)
        self.assertEqual(VERIFY.changed_line_gate_failed(receipt.value["changedLineCoverage"]),
                         SUMMARY.changed_lines_gate_failed(receipt.value["changedLineCoverage"]))
        for entry in (self.CHANGED, {**self.CHANGED, "passed": True}, {"status": "incomplete", "threshold": 80}, {"status": "incomplete", "threshold": None},
                      {"status": "measured", "threshold": None, "passed": None}, {"status": "not requested"}, self.HARDWARE,
                      {**self.HARDWARE, "passed": False}):
            self.assertEqual(VERIFY.changed_line_gate_failed(entry), SUMMARY.changed_lines_gate_failed(entry), entry)


class WorkflowConditionTests(unittest.TestCase):
    """The coverage steps of .github/workflows/pichi-ci.yml. The standard library reads no YAML, so the lines are read as
    text and the one expression that decides whether coverage was requested is evaluated for every kind of run."""

    @classmethod
    def setUpClass(cls):
        cls.text = (ROOT / ".github/workflows/pichi-ci.yml").read_text()
        cls.macos = cls.text.split("\n  macos:\n", 1)[1]

    def step(self, name):
        block = self.macos.split(f"      - name: {name}\n", 1)[1]
        return block.split("\n      - ", 1)[0]

    def requested(self, part, event, ref, coverage, name="COVERAGE", expected="1"):
        found = [line for line in self.macos.splitlines() if line.startswith(f"      {name}: ${{{{ ")]
        self.assertEqual(len(found), 1, f"{name} is defined once, at the job level")
        expression = found[0].split("${{ ", 1)[1].rsplit(" }}", 1)[0]
        translated = expression.replace("&&", " and ").replace("||", " or ")
        names = types.SimpleNamespace(matrix=types.SimpleNamespace(part=part), inputs=types.SimpleNamespace(coverage=coverage),
                                      github=types.SimpleNamespace(event_name=event, ref=ref))
        return eval(translated, {"__builtins__": {}}, vars(names)) == expected  # noqa: S307 - the repository's own workflow line

    def test_only_the_xctest_part_on_a_main_push_a_pull_request_or_a_dispatch_with_coverage_requests_it(self):
        main = "refs/heads/main"
        cases = (("xctest", "push", main, False, True), ("xctest", "push", "refs/heads/other", False, False),
                 ("xctest", "pull_request", "refs/pull/1/merge", False, True), ("xctest", "merge_group", "refs/heads/gh-readonly-queue/x", False, False),
                 ("xctest", "workflow_dispatch", "refs/heads/x", True, True), ("xctest", "workflow_dispatch", "refs/heads/x", False, False),
                 ("probes-1", "push", main, False, False), ("probes-2", "workflow_dispatch", main, True, False), ("ios", "push", main, True, False),
                 ("probes-1", "pull_request", "refs/pull/1/merge", False, False), ("ios", "pull_request", "refs/pull/1/merge", False, False))
        for part, event, ref, coverage, expected in cases:
            self.assertEqual(self.requested(part, event, ref, coverage), expected, (part, event, ref, coverage))

    def test_the_threshold_of_80_applies_to_pull_requests_and_to_a_dispatch_with_coverage_and_never_to_a_push(self):
        main = "refs/heads/main"
        cases = (("xctest", "pull_request", "refs/pull/1/merge", False, True), ("xctest", "workflow_dispatch", "refs/heads/x", True, True),
                 ("xctest", "workflow_dispatch", "refs/heads/x", False, False), ("xctest", "push", main, False, False),
                 ("xctest", "push", "refs/heads/other", True, False), ("xctest", "merge_group", "refs/heads/q", False, False),
                 ("probes-1", "pull_request", "refs/pull/1/merge", False, False), ("ios", "workflow_dispatch", "refs/heads/x", True, False))
        for part, event, ref, coverage, expected in cases:
            self.assertEqual(self.requested(part, event, ref, coverage, "CHANGED_LINE_THRESHOLD", "80"), expected, (part, event, ref, coverage))

    def test_a_threshold_always_comes_with_coverage(self):
        for part in ("xctest", "probes-1", "probes-2", "ios"):
            for event, ref in (("pull_request", "refs/pull/1/merge"), ("push", "refs/heads/main"), ("workflow_dispatch", "refs/heads/x"),
                               ("merge_group", "refs/heads/q")):
                for coverage in (True, False):
                    if self.requested(part, event, ref, coverage, "CHANGED_LINE_THRESHOLD", "80"):
                        self.assertTrue(self.requested(part, event, ref, coverage), (part, event, ref, coverage))

    def test_the_gate_step_reads_the_job_level_value_and_does_not_define_its_own(self):
        gate = self.step("Run the L1 gate")
        self.assertNotIn("COVERAGE: ", gate)
        self.assertNotIn("CHANGED_LINE_THRESHOLD: ", gate)
        self.assertIn('if [ "$COVERAGE" = "1" ]', gate)
        self.assertIn('--changed-line-threshold "$CHANGED_LINE_THRESHOLD"', gate)
        self.assertIn("exec python3 -S scripts/dev/verify", gate)

    def test_the_artifact_holds_both_json_files(self):
        step = self.step("Upload the coverage report")
        self.assertIn("coverage-report/coverage.json", step)
        self.assertIn("coverage-report/changed-line-coverage.json", step)

    def test_publishing_and_upload_run_only_for_a_requested_measurement_and_never_gate(self):
        for name in ("Publish the coverage report", "Upload the coverage report"):
            step = self.step(name)
            self.assertIn("\n        if: always() && env.COVERAGE == '1'\n", "\n" + step + "\n", name)
            self.assertIn("\n        continue-on-error: true\n", "\n" + step + "\n", name)


if __name__ == "__main__":
    unittest.main()
