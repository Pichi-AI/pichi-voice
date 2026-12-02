"""Portable regressions for scripts/dev/coverage-summary.py. They read a synthetic xccov report and never call xcrun."""
import importlib.machinery
import importlib.util
import io
import json
from pathlib import Path
import subprocess
import sys
import tempfile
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


if __name__ == "__main__":
    unittest.main()
