"""Portable regressions for scripts/dev/changed-line-coverage.py. They read synthetic diffs and synthetic xccov archive
output and never call xcrun; the git tests build a throwaway repository."""
import contextlib
import importlib.machinery
import importlib.util
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/dev/changed-line-coverage.py"
LOADER = importlib.machinery.SourceFileLoader("changed_line_coverage", str(SCRIPT))
SPEC = importlib.util.spec_from_loader("changed_line_coverage", LOADER)
CLC = importlib.util.module_from_spec(SPEC)
LOADER.exec_module(CLC)
REPO = "/work/repo"
A = "Sources/Fluid/Services/A.swift"
B = "Sources/Fluid/UI/B.swift"
M = "Sources/Mobile/Shared.swift"


def hunk(old, new, body=None):
    return f"@@ -{old} +{new} @@\n" + "".join(f"{line}\n" for line in (body or []))


def diff(path, *hunks, old=None, mode=""):
    return (f"diff --git a/{old or path} b/{path}\n{mode}--- a/{old or path}\n+++ b/{path}\n" + "".join(hunks))


def lines(*items):
    """xccov line objects: (line, executable, count) triples."""
    return [{"line": line, "isExecutable": executable, "executionCount": count, "subranges": []} for line, executable, count in items]


def archive(**files):
    return {f"{REPO}/{path.replace('__', '/')}": entries for path, entries in files.items()}


# The GitHub runner describes its own pull request in these variables, and changed-line-coverage.py reads them to find
# the head of the pull request. These tests build their own repositories and must not see the runner's pull request;
# the tests of that path set the variables themselves.
for _name in ("GITHUB_EVENT_NAME", "GITHUB_EVENT_PATH"):
    os.environ.pop(_name, None)


class DiffTests(unittest.TestCase):
    def test_added_and_modified_lines_of_the_new_side_are_listed(self):
        text = diff(A, hunk("3,2", "3,3", ["-a", "-b", "+x", "+y", "+z"]), hunk("10", "11", ["-gone", "+new"]))
        self.assertEqual(CLC.parse_diff(text), {A: [3, 4, 5, 11]})

    def test_a_pure_deletion_adds_no_line_and_a_new_file_adds_every_line(self):
        text = diff(A, hunk("7,2", "6,0", ["-a", "-b"])) + diff(B, hunk("0,0", "1,3", ["+1", "+2", "+3"]), mode="new file mode 100644\n")
        self.assertEqual(CLC.parse_diff(text), {B: [1, 2, 3]})

    def test_a_deleted_file_is_ignored(self):
        text = f"diff --git a/{A} b/{A}\ndeleted file mode 100644\n--- a/{A}\n+++ /dev/null\n@@ -1,2 +0,0 @@\n-a\n-b\n"
        self.assertEqual(CLC.parse_diff(text), {})

    def test_only_swift_files_under_sources_count(self):
        text = (diff("Tests/T.swift", hunk("1", "1", ["-a", "+b"])) + diff("Sources/Fluid/Strings.xcstrings", hunk("1", "1", ["-a", "+b"]))
                + diff("scripts/dev/verify", hunk("1", "1", ["-a", "+b"])) + diff(A, hunk("1", "1", ["-a", "+b"])))
        self.assertEqual(CLC.parse_diff(text), {A: [1]})

    def test_a_rename_follows_the_new_path_and_a_pure_rename_has_no_line(self):
        renamed = (f"diff --git a/Sources/Old.swift b/{A}\nsimilarity index 90%\nrename from Sources/Old.swift\nrename to {A}\n"
                   f"--- a/Sources/Old.swift\n+++ b/{A}\n" + hunk("4", "4", ["-a", "+b"]))
        pure = f"diff --git a/Sources/X.swift b/{B}\nsimilarity index 100%\nrename from Sources/X.swift\nrename to {B}\n"
        self.assertEqual(CLC.parse_diff(renamed + pure), {A: [4]})

    def test_an_added_line_that_looks_like_a_file_header_stays_a_line(self):
        text = diff(A, hunk("1", "1,2", ["-x", "+++ b/Sources/Fluid/Other.swift", "+--- not a header"]), hunk("9", "10", ["-y", "+z"]))
        self.assertEqual(CLC.parse_diff(text), {A: [1, 2, 10]})

    def test_the_no_newline_marker_and_quoted_names_are_read(self):
        text = (diff(A, hunk("1", "1", ["-a", "\\ No newline at end of file", "+b", "\\ No newline at end of file"]))
                + 'diff --git "a/Sources/Q\\"s.swift" "b/Sources/Q\\"s.swift"\n--- "a/Sources/Q\\"s.swift"\n+++ "b/Sources/Q\\"s.swift"\n'
                + hunk("2", "2", ["-a", "+b"]))
        self.assertEqual(CLC.parse_diff(text), {A: [1], 'Sources/Q"s.swift': [2]})

    def test_a_name_with_a_space_loses_the_trailing_tab_git_adds(self):
        text = diff("Sources/My File.swift", hunk("1", "1", ["-a", "+b"])).replace("+++ b/Sources/My File.swift", "+++ b/Sources/My File.swift\t")
        self.assertEqual(CLC.parse_diff(text), {"Sources/My File.swift": [1]})

    def test_an_unreadable_hunk_header_is_an_incomplete_measurement_and_not_an_empty_change(self):
        with self.assertRaises(CLC.Incomplete):
            CLC.parse_diff(diff(A, "@@ broken @@\n"))

    def test_ranges_join_consecutive_lines(self):
        self.assertEqual(CLC.ranges([5, 1, 2, 3, 9, 10, 7]), [[1, 3], [5, 5], [7, 7], [9, 10]])


class TableTests(unittest.TestCase):
    def test_a_documented_object_becomes_a_table_of_executable_and_covered(self):
        data = archive(**{"Sources__Fluid__Services__A.swift": lines((1, False, 0), (2, True, 3), (3, True, 0))})
        table = CLC.table_from(data, REPO, A)
        self.assertEqual(table, {1: (False, False), 2: (True, True), 3: (True, False)})

    def test_a_line_seen_twice_is_executable_if_any_is_and_covered_if_any_ran(self):
        data = {f"{REPO}/{A}": lines((4, True, 0), (4, True, 2), (5, False, 0), (5, True, 0))}
        self.assertEqual(CLC.table_from(data, REPO, A), {4: (True, True), 5: (True, False)})

    def test_a_non_executable_line_may_omit_the_count_but_an_executable_one_may_not(self):
        data = {f"{REPO}/{A}": [{"line": 1, "isExecutable": False}]}
        self.assertEqual(CLC.table_from(data, REPO, A), {1: (False, False)})
        for bad in ([{"line": 1, "isExecutable": True}], [{"line": 1, "isExecutable": True, "executionCount": -1}],
                    [{"line": 1, "isExecutable": True, "executionCount": "3"}]):
            with self.assertRaises(CLC.Incomplete, msg=bad) as caught:
                CLC.table_from({f"{REPO}/{A}": bad}, REPO, A)
            self.assertIn("unrecognized xccov archive format", str(caught.exception))

    def test_every_other_shape_is_named_as_unrecognized(self):
        cases = (["not", "an", "object"], {f"{REPO}/{A}": "text"}, {f"{REPO}/{A}": ["x"]}, {f"{REPO}/{A}": [{"isExecutable": True, "executionCount": 1}]},
                 {f"{REPO}/{A}": [{"line": 0, "isExecutable": True, "executionCount": 1}]},
                 {f"{REPO}/{A}": [{"line": 1, "isExecutable": "yes", "executionCount": 1}]}, {"/x/a.swift": [], "/x/b.swift": []},
                 {f"{REPO}/{A}": [{"line": True, "isExecutable": True, "executionCount": 1}]})
        for data in cases:
            with self.assertRaises(CLC.Incomplete, msg=data) as caught:
                CLC.table_from(data, REPO, A)
            self.assertIn("unrecognized xccov archive format", str(caught.exception), data)

    def test_an_empty_answer_holds_no_file(self):
        self.assertIsNone(CLC.table_from({}, REPO, A))
        self.assertIsNone(CLC.table_from({f"{REPO}/{A}": []}, REPO, A))

    def test_a_single_key_in_another_spelling_is_the_asked_file(self):
        self.assertEqual(CLC.table_from({"/private/work/repo/" + A: lines((2, True, 1))}, REPO, A), {2: (True, True)})


class FakeXccov:
    """Answers xcrun xccov calls from a table of path to (exit code, output)."""

    def __init__(self, listing="", files=None, listing_code=0, seconds=0):
        self.listing, self.listing_code, self.files, self.calls, self.seconds, self.now = listing, listing_code, files or {}, [], seconds, 0.0

    def clock(self):
        return self.now

    def __call__(self, command, timeout):
        self.calls.append((command, timeout))
        self.now += self.seconds
        if "--file-list" in command:
            return self.listing_code, self.listing, "listing failed" if self.listing_code else ""
        path = command[command.index("--file") + 1]
        result = self.files.get(path, (1, "", "no such file in the archive"))
        if isinstance(result, BaseException):
            raise result
        return result


def run_entry(changes, fake, threshold=80, bundle="x.xcresult", **options):
    with tempfile.TemporaryDirectory() as temporary:
        text = "".join(diff(path, *[hunk("1", f"{first},{count}", [f"+{n}" for n in range(count)]) for first, count in groups])
                       for path, groups in changes.items())
        diff_file = Path(temporary) / "change.diff"
        diff_file.write_text(text)
        (Path(temporary) / bundle).mkdir()
        return CLC.evaluate("origin/main", threshold, REPO, str(Path(temporary) / bundle), diff_file=str(diff_file), run=fake,
                            clock=fake.clock, **options)


def listing(*paths):
    return "\n".join(f"{REPO}/{path}" for path in paths) + "\n"


def answer(path, *items):
    return 0, json.dumps({f"{REPO}/{path}": lines(*items)}), ""


class XccovTests(unittest.TestCase):
    def test_each_changed_file_is_asked_once_with_the_documented_command(self):
        fake = FakeXccov(listing(A, B), {f"{REPO}/{A}": answer(A, (1, True, 1)), f"{REPO}/{B}": answer(B, (1, True, 0))})
        entry = run_entry({A: [(1, 1)], B: [(1, 1)]}, fake)
        commands = [call[0] for call in fake.calls if "--file-list" not in call[0]]
        self.assertEqual(commands[0][:6], ["xcrun", "xccov", "view", "--archive", "--json", "--file"])
        self.assertEqual([command[6] for command in commands], [f"{REPO}/{A}", f"{REPO}/{B}"])
        self.assertTrue(all(command[-1].endswith("x.xcresult") for command in commands))
        self.assertEqual((entry["status"], entry["executable"], entry["covered"], entry["percent"]), ("measured", 2, 1, 50.0))

    def test_a_file_missing_from_the_archive_is_not_measured_and_costs_no_call(self):
        fake = FakeXccov(listing(A), {f"{REPO}/{A}": answer(A, (1, True, 1))})
        entry = run_entry({A: [(1, 1)], M: [(1, 5)]}, fake)
        self.assertEqual(entry["notMeasured"], [M])
        self.assertEqual((entry["executable"], entry["covered"], entry["passed"]), (1, 1, True))
        self.assertEqual(len([call for call in fake.calls if "--file-list" not in call[0]]), 1)

    def test_only_a_mobile_change_leaves_nothing_to_gate(self):
        entry = run_entry({M: [(1, 5)]}, FakeXccov(listing(A)))
        self.assertEqual((entry["status"], entry["executable"], entry["notMeasured"], entry["passed"]), ("measured", 0, [M], True))

    def test_without_a_usable_list_an_empty_answer_means_not_measured_and_an_error_means_incomplete(self):
        entry = run_entry({A: [(1, 1)], B: [(1, 1)]}, FakeXccov("", {f"{REPO}/{A}": (0, "", ""), f"{REPO}/{B}": answer(B, (1, True, 1))}, listing_code=1))
        self.assertEqual((entry["status"], entry["notMeasured"], entry["covered"]), ("measured", [A], 1))
        entry = run_entry({A: [(1, 1)]}, FakeXccov("", {}, listing_code=1))
        self.assertEqual(entry["status"], "incomplete")
        self.assertIn("xccov exited 1 for " + A, entry["reason"])

    def test_every_xccov_failure_is_incomplete_with_its_reason(self):
        timeout = subprocess.TimeoutExpired(["xcrun"], 120)
        cases = (("xccov exited 2 for " + A + ": boom", (2, "", "boom\nmore")), ("ran longer than 120 s", timeout),
                 ("could not run", OSError("xcrun is gone")), ("unrecognized xccov archive format: the output for " + A + " is not JSON", (0, "{oops", "")),
                 ("unrecognized xccov archive format: the top level", (0, "[1]", "")),
                 ("unrecognized xccov archive format: a line entry", (0, json.dumps({f"{REPO}/{A}": [1]}), "")))
        for reason, result in cases:
            entry = run_entry({A: [(1, 1)]}, FakeXccov(listing(A), {f"{REPO}/{A}": result}))
            self.assertEqual(entry["status"], "incomplete", reason)
            self.assertIn(reason, entry["reason"])
            self.assertIs(entry["passed"], False)
            self.assertTrue(CLC.gate_failed(entry))

    def test_an_archive_under_another_path_prefix_is_incomplete_and_not_a_pass(self):
        other = "/Users/runner/other/" + A
        fake = FakeXccov(other + "\n", {f"{REPO}/{A}": (0, "", "")})
        entry = run_entry({A: [(1, 1)]}, fake)
        self.assertEqual(entry["status"], "incomplete")
        self.assertIn("path prefix mismatch", entry["reason"])
        self.assertIn(other, entry["reason"])
        self.assertTrue(CLC.gate_failed(entry))
        self.assertEqual([call for call in fake.calls if "--file-list" not in call[0]], [])
        self.assertIn("incomplete: path prefix mismatch", CLC.describe(entry))

    def test_a_case_variant_of_the_repository_path_is_a_mismatch_too(self):
        entry = run_entry({A: [(1, 1)]}, FakeXccov(f"/WORK/REPO/{A.lower()}\n"))
        self.assertEqual(entry["status"], "incomplete")
        self.assertIn("path prefix mismatch", entry["reason"])

    def test_an_archive_with_no_file_under_the_repository_root_is_incomplete_even_without_a_matching_name(self):
        entry = run_entry({A: [(1, 1)]}, FakeXccov("/Users/runner/other/Sources/Fluid/Else.swift\n"))
        self.assertEqual(entry["status"], "incomplete")
        self.assertIn("none of the 1 files of the coverage archive is under the repository root " + REPO, entry["reason"])

    def test_a_mismatch_is_found_even_when_another_changed_file_matches(self):
        fake = FakeXccov(listing(A) + "/Users/runner/other/" + B + "\n", {f"{REPO}/{A}": answer(A, (1, True, 1))})
        entry = run_entry({A: [(1, 1)], B: [(1, 1)]}, fake)
        self.assertEqual(entry["status"], "incomplete")
        self.assertIn(B, entry["reason"])

    def test_a_mobile_only_change_is_still_not_measured_when_the_archive_is_under_the_root(self):
        entry = run_entry({M: [(1, 1)]}, FakeXccov(listing(A, B)))
        self.assertEqual((entry["status"], entry["notMeasured"], entry["passed"]), ("measured", [M], True))

    def test_the_headline_says_when_every_changed_file_was_not_measured(self):
        entry = run_entry({M: [(1, 1)], "Sources/Mobile/Other.swift": [(1, 1)]}, FakeXccov(listing(A)))
        self.assertIn("all 2 changed files were not measured", CLC.describe(entry))
        self.assertNotIn("no changed executable lines", CLC.describe(entry))
        one = run_entry({M: [(1, 1)]}, FakeXccov(listing(A)))
        self.assertIn("the only changed file was not measured", CLC.describe(one))
        measured = run_entry({A: [(1, 1)], M: [(1, 1)]}, FakeXccov(listing(A), {f"{REPO}/{A}": answer(A, (1, False, 0))}))
        self.assertEqual(CLC.describe(measured), "no changed executable lines under Sources/")

    def test_a_missing_bundle_is_incomplete(self):
        entry = CLC.evaluate("origin/main", 80, REPO, "/no/such.xcresult", diff_file=self.diff_with_a_file())
        self.assertEqual(entry["status"], "incomplete")
        self.assertIn("the test result bundle is missing: /no/such.xcresult", entry["reason"])

    def diff_with_a_file(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        path = Path(folder.name) / "d.diff"
        path.write_text(diff(A, hunk("1", "1", ["-a", "+b"])))
        return str(path)

    def test_the_total_time_of_all_calls_is_limited(self):
        many = {path: [(1, 1)] for path in (A, B, "Sources/Fluid/C.swift")}
        files = {f"{REPO}/{path}": answer(path, (1, True, 1)) for path in many}
        entry = run_entry(many, FakeXccov(listing(*many), files, seconds=250))
        self.assertEqual(entry["status"], "incomplete")
        self.assertIn("time limit of 600 s", entry["reason"])
        seen = FakeXccov(listing(A), {f"{REPO}/{A}": answer(A, (1, True, 1))}, seconds=0)
        run_entry({A: [(1, 1)]}, seen)
        self.assertTrue(all(call[1] <= CLC.XCCOV_CALL_SECONDS for call in seen.calls))


class ThresholdTests(unittest.TestCase):
    def entry(self, covered, uncovered, threshold=80):
        items = [(n, True, 1) for n in range(1, covered + 1)] + [(n, True, 0) for n in range(covered + 1, covered + uncovered + 1)]
        fake = FakeXccov(listing(A), {f"{REPO}/{A}": answer(A, *items)})
        return run_entry({A: [(1, covered + uncovered)]}, fake, threshold)

    def test_below_the_threshold_fails_with_the_uncovered_ranges(self):
        entry = self.entry(7, 3)
        self.assertEqual((entry["percent"], entry["passed"]), (70.0, False))
        self.assertEqual(entry["files"], [{"path": A, "executable": 10, "covered": 7, "uncovered": [[8, 10]]}])
        self.assertTrue(CLC.gate_failed(entry))

    def test_exactly_the_threshold_passes_and_above_it_passes(self):
        for covered, uncovered in ((8, 2), (9, 1), (10, 0)):
            entry = self.entry(covered, uncovered)
            self.assertTrue(entry["passed"], (covered, uncovered))
            self.assertFalse(CLC.gate_failed(entry))

    def test_one_line_under_the_threshold_fails_without_rounding_help(self):
        # 799 of 1000 is 79.9 percent: it must not be rounded up into a pass.
        fake = FakeXccov(listing(A), {f"{REPO}/{A}": answer(A, *([(n, True, 1) for n in range(1, 800)] + [(n, True, 0) for n in range(800, 1001)]))})
        entry = run_entry({A: [(1, 1000)]}, fake, 80)
        self.assertEqual((entry["percent"], entry["passed"]), (79.9, False))

    def test_the_whole_change_counts_and_not_each_file(self):
        fake = FakeXccov(listing(A, B), {f"{REPO}/{A}": answer(A, *[(n, True, 1) for n in range(1, 10)]),
                                          f"{REPO}/{B}": answer(B, (1, True, 0))})
        entry = run_entry({A: [(1, 9)], B: [(1, 1)]}, fake, 80)
        self.assertEqual((entry["executable"], entry["covered"], entry["passed"]), (10, 9, True))
        self.assertEqual(entry["files"][1]["uncovered"], [[1, 1]])

    def test_lines_the_compiler_does_not_execute_are_not_counted(self):
        fake = FakeXccov(listing(A), {f"{REPO}/{A}": answer(A, (1, False, 0), (2, True, 4), (3, False, 0), (4, True, 0))})
        entry = run_entry({A: [(1, 4), (9, 3)]}, fake)
        self.assertEqual((entry["executable"], entry["covered"]), (2, 1))
        self.assertEqual(entry["files"][0]["uncovered"], [[4, 4]])

    def test_a_file_without_an_executable_changed_line_is_not_listed(self):
        fake = FakeXccov(listing(A), {f"{REPO}/{A}": answer(A, (1, False, 0))})
        entry = run_entry({A: [(1, 1)]}, fake)
        self.assertEqual((entry["executable"], entry["files"], entry["passed"], entry["percent"]), (0, [], True, None))

    def test_an_empty_change_passes_even_with_no_bundle(self):
        with tempfile.TemporaryDirectory() as temporary:
            empty = Path(temporary) / "empty.diff"
            empty.write_text("")
            entry = CLC.evaluate("origin/main", 80, REPO, None, diff_file=str(empty))
        self.assertEqual((entry["status"], entry["executable"], entry["covered"], entry["passed"], entry["files"]), ("measured", 0, 0, True, []))

    def test_without_a_threshold_nothing_fails(self):
        entry = self.entry(1, 9, None)
        self.assertEqual((entry["status"], entry["threshold"], entry["passed"], entry["percent"]), ("measured", None, None, 10.0))
        self.assertFalse(CLC.gate_failed(entry))
        bad = run_entry({A: [(1, 1)]}, FakeXccov(listing(A), {f"{REPO}/{A}": (3, "", "boom")}), None)
        self.assertEqual(bad["status"], "incomplete")
        self.assertFalse(CLC.gate_failed(bad))

    def test_the_listed_ranges_are_capped_and_the_rest_is_counted(self):
        items = [(n, True, 0) if n % 2 else (n, False, 0) for n in range(1, 120)]
        fake = FakeXccov(listing(A), {f"{REPO}/{A}": answer(A, *items)})
        entry = run_entry({A: [(1, 119)]}, fake)
        row = entry["files"][0]
        self.assertEqual(len(row["uncovered"]), CLC.RANGES_PER_FILE)
        self.assertEqual(row["uncoveredOmitted"], 60 - CLC.RANGES_PER_FILE)
        self.assertEqual((row["executable"], row["covered"]), (60, 0))

    def test_the_listed_files_are_capped_and_the_rest_is_counted(self):
        paths = [f"Sources/Fluid/F{n:03}.swift" for n in range(CLC.FILES_LISTED + 7)]
        fake = FakeXccov(listing(*paths), {f"{REPO}/{path}": answer(path, (1, True, 0)) for path in paths})
        entry = run_entry({path: [(1, 1)] for path in paths}, fake)
        self.assertEqual((len(entry["files"]), entry["filesOmitted"], entry["executable"]), (CLC.FILES_LISTED, 7, CLC.FILES_LISTED + 7))

    def test_the_entry_has_every_documented_key(self):
        entry = self.entry(8, 2)
        for key in ("status", "base", "mergeBase", "threshold", "executable", "covered", "percent", "passed", "changedFiles", "notMeasured", "files", "filesOmitted",
                    "mergedHistoryLines", "mergedHistoryFiles", "mergedHistoryFilesOmitted"):
            self.assertIn(key, entry)
        self.assertEqual((entry["base"], entry["threshold"]), ("origin/main", 80))
        json.dumps(entry)


class FolderTests(unittest.TestCase):
    def folder(self, **files):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        for name, value in files.items():
            Path(directory.name, name).write_text(value if isinstance(value, str) else json.dumps(value))
        return directory.name

    def evaluate(self, folder, changes, threshold=80):
        with tempfile.TemporaryDirectory() as temporary:
            diff_file = Path(temporary) / "c.diff"
            diff_file.write_text("".join(diff(path, hunk("1", f"1,{count}", ["+x"] * count)) for path, count in changes.items()))
            return CLC.evaluate("origin/main", threshold, REPO, archive_dir=folder, diff_file=str(diff_file))

    def test_saved_per_file_output_is_read_from_a_folder_and_merged(self):
        folder = self.folder(**{"a.json": {f"{REPO}/{A}": lines((1, True, 1), (2, True, 0))},
                                "b.json": {f"{REPO}/{B}": lines((1, True, 1))}})
        entry = self.evaluate(folder, {A: 2, B: 1, M: 3})
        self.assertEqual((entry["executable"], entry["covered"], entry["notMeasured"], entry["passed"]), (3, 2, [M], False))

    def test_a_folder_that_is_not_there_or_holds_bad_json_is_incomplete(self):
        self.assertEqual(self.evaluate("/no/such/folder", {A: 1})["status"], "incomplete")
        bad = self.evaluate(self.folder(**{"a.json": "{oops"}), {A: 1})
        self.assertEqual(bad["status"], "incomplete")
        self.assertIn("unrecognized xccov archive format", bad["reason"])
        listy = self.evaluate(self.folder(**{"a.json": []}), {A: 1})
        self.assertIn("unrecognized xccov archive format", listy["reason"])

    def test_a_folder_recorded_under_another_path_prefix_is_incomplete(self):
        folder = self.folder(**{"a.json": {"/Users/runner/other/" + A: lines((1, True, 0))}})
        entry = self.evaluate(folder, {A: 1})
        self.assertEqual(entry["status"], "incomplete")
        self.assertIn("path prefix mismatch", entry["reason"])
        self.assertTrue(CLC.gate_failed(entry))
        unrelated = self.evaluate(self.folder(**{"a.json": {"/Users/runner/other/Sources/Fluid/Else.swift": lines((1, True, 0))}}), {A: 1})
        self.assertIn("none of the 1 files of the coverage archive is under the repository root", unrelated["reason"])

    def test_a_folder_under_the_root_still_leaves_a_mobile_file_not_measured(self):
        entry = self.evaluate(self.folder(**{"a.json": {f"{REPO}/{A}": lines((1, True, 1))}}), {M: 2})
        self.assertEqual((entry["status"], entry["notMeasured"], entry["passed"]), ("measured", [M], True))

    def test_an_empty_folder_measures_nothing_and_says_so(self):
        entry = self.evaluate(self.folder(), {A: 1})
        self.assertEqual((entry["status"], entry["executable"], entry["notMeasured"]), ("measured", 0, [A]))


class RepoCase(unittest.TestCase):
    """A real temporary repository with one base commit on main: a 20-line A and a 20-line Old.swift."""

    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.git("init", "-q", "-b", "main")
        self.write(A, "".join(f"let a{n} = {n}\n" for n in range(1, 21)))
        self.write("Sources/Fluid/Old.swift", "".join(f"let o{n} = {n}\n" for n in range(1, 21)))
        self.git("add", "-A")
        self.git("commit", "-qm", "base")

    def git(self, *arguments, check=True):
        environment = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t",
                       "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_SYSTEM": "/dev/null"}
        return subprocess.run(["git", *arguments], cwd=self.root, env=environment, check=check, capture_output=True, text=True).stdout

    def write(self, path, text):
        target = self.root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text)


class GitTests(RepoCase):
    """A real repository: the merge base, the committed change only, and a rename."""

    def test_the_merge_base_decides_and_a_moved_main_does_not_leak_into_the_change(self):
        self.git("checkout", "-q", "-b", "feature")
        self.write(A, "".join(f"let a{n} = {n}\n" if n not in (3, 4) else f"let changed{n} = 0\n" for n in range(1, 21)) + "let tail = 1\n")
        self.git("commit", "-qam", "feature")
        self.git("checkout", "-q", "main")
        self.write("Sources/Fluid/Main.swift", "let main = 1\n")
        self.git("add", "-A")
        self.git("commit", "-qm", "main moved")
        self.git("checkout", "-q", "feature")
        merge_base, text = CLC.git_changes(str(self.root), "main")
        self.assertEqual(merge_base, self.git("rev-parse", "main~1").strip())
        self.assertEqual(CLC.parse_diff(text), {A: [3, 4, 21]})

    def test_a_renamed_and_edited_file_keeps_its_new_lines_only(self):
        self.git("checkout", "-q", "-b", "feature")
        self.git("mv", "Sources/Fluid/Old.swift", "Sources/Fluid/New.swift")
        self.write("Sources/Fluid/New.swift", "".join(f"let o{n} = {n}\n" if n != 7 else "let edited = 1\n" for n in range(1, 21)))
        self.git("add", "-A")
        self.git("commit", "-qm", "rename")
        _, text = CLC.git_changes(str(self.root), "main")
        self.assertEqual(CLC.parse_diff(text), {"Sources/Fluid/New.swift": [7]})

    def test_a_deleted_file_and_an_uncommitted_edit_are_not_part_of_the_change(self):
        self.git("checkout", "-q", "-b", "feature")
        self.git("rm", "-q", "Sources/Fluid/Old.swift")
        self.git("commit", "-qm", "delete")
        self.write(A, "let dirty = 1\n")
        _, text = CLC.git_changes(str(self.root), "main")
        self.assertEqual(CLC.parse_diff(text), {})

    def test_an_unknown_base_is_incomplete_with_the_git_message(self):
        entry = CLC.evaluate("no-such-ref", 80, str(self.root), bundle=str(self.root))
        self.assertEqual(entry["status"], "incomplete")
        self.assertIn("git merge-base exited", entry["reason"])

    def test_the_whole_path_from_git_through_the_archive_to_the_entry(self):
        self.git("checkout", "-q", "-b", "feature")
        self.write(A, "".join(f"let a{n} = {n}\n" for n in range(1, 18)) + "let x = 1\nlet y = 2\nlet z = 3\n")
        self.git("commit", "-qam", "feature")
        bundle = self.root / "t.xcresult"
        bundle.mkdir()
        absolute = f"{self.root}/{A}"
        fake = FakeXccov("\n".join([absolute, ""]), {absolute: (0, json.dumps({absolute: lines((18, True, 1), (19, True, 0), (20, True, 0))}), "")})
        entry = CLC.evaluate("main", 80, str(self.root), str(bundle), run=fake, clock=fake.clock)
        self.assertEqual((entry["status"], entry["executable"], entry["covered"], entry["passed"]), ("measured", 3, 1, False))
        self.assertEqual(entry["mergeBase"], self.git("rev-parse", "main").strip())
        self.assertEqual(entry["files"][0]["uncovered"], [[19, 20]])


def a_with(**edits):
    """The text of A with some of its 20 lines replaced: a_with(l3="let x = 1")."""
    return "".join(edits.get(f"l{n}", f"let a{n} = {n}\n").rstrip("\n") + "\n" for n in range(1, 21))


class MergedHistoryTests(RepoCase):
    """Changed lines that came in through a non-first parent are merged history and are not gated."""

    UPSTREAM = "Sources/Fluid/Upstream.swift"

    def commit_upstream(self, a_edits=None):
        """A side branch off main: a new file of 10 lines and, optionally, edits of A."""
        self.git("checkout", "-q", "-b", "upstream")
        self.write(self.UPSTREAM, "".join(f"let u{n} = {n}\n" for n in range(1, 11)))
        if a_edits:
            self.write(A, a_with(**a_edits))
        self.git("add", "-A")
        self.git("commit", "-qm", "upstream")
        self.git("checkout", "-q", "main")

    def feature(self, **edits):
        self.git("checkout", "-q", "-b", "feature", "main")
        if edits:
            self.write(A, a_with(**edits))
            self.git("commit", "-qam", "own")

    def evaluate(self, covered=(), uncovered=(), others=(), threshold=80, pr_head=None, path=A):
        """The entry for a file (A) through a fake xccov that holds it and the given extra files (all lines uncovered)."""
        bundle = self.root / "t.xcresult"
        bundle.mkdir(exist_ok=True)
        absolute = f"{self.root}/{path}"
        items = [(n, True, 1) for n in covered] + [(n, True, 0) for n in uncovered]
        files = {absolute: (0, json.dumps({absolute: lines(*items)}), "")}
        names = [absolute]
        for path in others:
            other = f"{self.root}/{path}"
            names.append(other)
            files[other] = (0, json.dumps({other: lines(*[(n, True, 0) for n in range(1, 40)])}), "")
        self.fake = FakeXccov("\n".join(names) + "\n", files)
        return CLC.evaluate("main", threshold, str(self.root), str(bundle), run=self.fake, clock=self.fake.clock, pr_head=pr_head)

    def merge_ref(self, branch):
        """What actions/checkout gets on a pull_request run: main moved ahead, then a detached no-ff merge of the branch into it.
        Returns the head commit of the branch, the second parent of the checked out commit."""
        head = self.git("rev-parse", branch).strip()
        self.git("checkout", "-q", "main")
        self.write("Sources/Fluid/Main.swift", "let main = 1\n")
        self.git("add", "-A")
        self.git("commit", "-qm", "main moved")
        self.git("checkout", "-q", "--detach", "main")
        self.git("merge", "-q", "--no-ff", "-m", "Merge pull request", head)
        return head

    def asked(self):
        return [call[0][call[0].index("--file") + 1] for call in self.fake.calls if "--file" in call[0]]

    def test_an_upstream_style_merge_is_not_gated_and_its_lines_are_counted(self):
        self.commit_upstream(a_edits={"l5": "let up5 = 0\n", "l6": "let up6 = 0\n"})
        self.feature(l15="let own15 = 0\n")
        self.git("merge", "-q", "--no-ff", "-m", "sync", "upstream")
        entry = self.evaluate(uncovered=[15], others=[self.UPSTREAM])
        self.assertEqual((entry["status"], entry["executable"], entry["covered"], entry["passed"]), ("measured", 1, 0, False))
        self.assertEqual(entry["files"][0]["uncovered"], [[15, 15]])
        self.assertEqual(entry["mergedHistoryLines"], 12)
        self.assertEqual(entry["mergedHistoryFiles"], [{"path": self.UPSTREAM, "lines": 10}, {"path": A, "lines": 2}])
        self.assertEqual(entry["mergedHistoryFilesOmitted"], 0)
        self.assertEqual(entry["changedFiles"], 1)
        self.assertEqual(self.asked(), [f"{self.root}/{A}"], "the merged-history-only file costs no xccov call")
        self.assertIn("12 changed lines of merged history in 2 files were not gated", CLC.describe(entry))

    def test_a_pure_sync_merge_gates_nothing_and_needs_no_xccov_call_at_all(self):
        self.commit_upstream(a_edits={"l2": "let up2 = 0\n"})
        self.git("checkout", "-q", "-b", "feature", "main")
        self.git("merge", "-q", "--no-ff", "-m", "sync", "upstream")
        entry = self.evaluate(others=[self.UPSTREAM])
        self.assertEqual((entry["status"], entry["executable"], entry["passed"], entry["changedFiles"]), ("measured", 0, True, 0))
        self.assertEqual(entry["mergedHistoryLines"], 11)
        self.assertEqual(self.fake.calls, [])
        self.assertFalse(CLC.gate_failed(entry))
        self.assertIn("no changed executable lines under Sources/ (11 changed lines of merged history in 2 files were not gated)", CLC.describe(entry))

    def test_an_edit_made_in_the_merge_commit_is_gated(self):
        self.commit_upstream(a_edits={"l8": "let up8 = 0\n", "l9": "let up9 = 0\n"})
        self.feature(l8="let own8 = 0\n")
        self.git("merge", "-q", "--no-ff", "-m", "sync", "upstream", check=False)
        self.assertIn("UU", self.git("status", "--porcelain"), "the merge must stop on a conflict")
        self.write(A, a_with(l8="let resolved8 = 0\n", l9="let up9 = 0\n"))
        self.git("add", "-A")
        self.git("commit", "-qm", "sync with a conflict resolved")
        entry = self.evaluate(covered=[8], uncovered=[])
        self.assertEqual((entry["status"], entry["executable"], entry["covered"]), ("measured", 1, 1))
        self.assertEqual(entry["mergedHistoryFiles"], [{"path": self.UPSTREAM, "lines": 10}, {"path": A, "lines": 1}])
        self.assertEqual(entry["mergedHistoryLines"], 11)

    def test_the_commits_of_a_normal_change_are_all_gated(self):
        self.feature(l2="let one = 1\n")
        self.write(A, a_with(l2="let one = 1\n", l12="let two = 2\n"))
        self.git("commit", "-qam", "second")
        entry = self.evaluate(uncovered=[2, 12])
        self.assertEqual((entry["executable"], entry["covered"], entry["mergedHistoryLines"], entry["mergedHistoryFiles"]), (2, 0, 0, []))
        self.assertNotIn("merged history", CLC.describe(entry))

    def test_merging_the_base_into_the_branch_adds_nothing(self):
        self.feature(l3="let own3 = 0\n")
        self.git("checkout", "-q", "main")
        self.write("Sources/Fluid/Main.swift", "let main = 1\n")
        self.write(A, a_with(l18="let main18 = 0\n"))
        self.git("add", "-A")
        self.git("commit", "-qm", "main moved")
        self.git("checkout", "-q", "feature")
        self.git("merge", "-q", "--no-ff", "-m", "update from main", "main")
        entry = self.evaluate(uncovered=[3], others=["Sources/Fluid/Main.swift"])
        self.assertEqual((entry["executable"], entry["changedFiles"], entry["mergedHistoryLines"]), (1, 1, 0))
        self.assertEqual(self.asked(), [f"{self.root}/{A}"])

    def test_on_the_merge_ref_of_a_pull_request_the_lines_of_the_pull_request_are_gated(self):
        self.feature(l3="let own3 = 0\n")
        self.write(A, a_with(l3="let own3 = 0\n", l9="let own9 = 0\n"))
        self.git("commit", "-qam", "second")
        head = self.merge_ref("feature")
        entry = self.evaluate(uncovered=[3, 9], pr_head=head, others=["Sources/Fluid/Main.swift"])
        self.assertEqual((entry["status"], entry["executable"], entry["covered"], entry["passed"]), ("measured", 2, 0, False))
        self.assertEqual((entry["mergedHistoryLines"], entry["mergedHistoryFiles"], entry["changedFiles"]), (0, [], 1))
        self.assertEqual(self.asked(), [f"{self.root}/{A}"])

    def test_the_merge_ref_of_a_pull_request_without_its_head_reads_as_merged_history(self):
        self.feature(l3="let own3 = 0\n")
        self.merge_ref("feature")
        entry = self.evaluate(uncovered=[3])
        self.assertEqual((entry["executable"], entry["mergedHistoryLines"], entry["changedFiles"]), (0, 1, 0))
        self.assertEqual(self.fake.calls, [])

    def test_the_merge_ref_of_an_upstream_sync_pull_request_gates_only_its_own_lines(self):
        self.commit_upstream(a_edits={"l5": "let up5 = 0\n"})
        self.feature(l15="let own15 = 0\n")
        self.git("merge", "-q", "--no-ff", "-m", "sync", "upstream")
        head = self.merge_ref("feature")
        entry = self.evaluate(uncovered=[15], pr_head=head, others=[self.UPSTREAM])
        self.assertEqual((entry["executable"], entry["covered"], entry["changedFiles"]), (1, 0, 1))
        self.assertEqual(entry["mergedHistoryFiles"], [{"path": self.UPSTREAM, "lines": 10}, {"path": A, "lines": 1}])
        self.assertEqual(self.asked(), [f"{self.root}/{A}"])

    def test_the_merge_ref_of_a_branch_that_merged_the_base_gates_its_own_lines_only(self):
        self.feature(l3="let own3 = 0\n")
        self.git("checkout", "-q", "main")
        self.write(A, a_with(l18="let main18 = 0\n"))
        self.git("commit", "-qam", "main edit")
        self.git("checkout", "-q", "feature")
        self.git("merge", "-q", "--no-ff", "-m", "update from main", "main")
        head = self.merge_ref("feature")
        entry = self.evaluate(uncovered=[3], pr_head=head)
        self.assertEqual((entry["executable"], entry["mergedHistoryLines"]), (1, 0))

    def test_a_pull_request_head_that_is_not_part_of_the_checkout_is_incomplete(self):
        self.feature(l3="let own3 = 0\n")
        self.git("checkout", "-q", "--detach", "main")
        elsewhere = "b" * 40
        self.git("merge", "-q", "--no-ff", "-m", "Merge pull request", "feature")
        entry = self.evaluate(uncovered=[3], pr_head=elsewhere)
        self.assertEqual(entry["status"], "incomplete")
        self.assertIn("neither HEAD nor a parent of HEAD", entry["reason"])
        self.assertTrue(CLC.gate_failed(entry))

    def test_the_head_of_the_pull_request_comes_from_the_github_event_and_a_broken_event_fails_closed(self):
        event = self.root / "event.json"
        head = "a" * 40
        event.write_text(json.dumps({"pull_request": {"head": {"sha": head}}}))
        environ = {"GITHUB_EVENT_NAME": "pull_request", "GITHUB_EVENT_PATH": str(event)}
        self.assertEqual(CLC.event_pr_head(environ), head)
        self.assertIsNone(CLC.event_pr_head({"GITHUB_EVENT_NAME": "push", "GITHUB_EVENT_PATH": str(event)}))
        self.assertIsNone(CLC.event_pr_head({}))
        for broken in ('{"pull_request": {}}', "not json", '{"pull_request": {"head": {"sha": "abc"}}}'):
            event.write_text(broken)
            with self.assertRaises(CLC.Incomplete):
                CLC.event_pr_head(environ)
        with self.assertRaises(CLC.Incomplete):
            CLC.event_pr_head({"GITHUB_EVENT_NAME": "pull_request"})

    def test_the_command_line_fails_closed_when_the_pull_request_event_cannot_be_read(self):
        output = self.root / "entry.json"
        environ = {"GITHUB_EVENT_NAME": "pull_request", "GITHUB_EVENT_PATH": str(self.root / "missing.json")}
        out, err = io.StringIO(), io.StringIO()
        with mock.patch.dict(os.environ, environ), contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = CLC.main(["--base", "main", "--xcresult", str(self.root / "t.xcresult"), "--threshold", "80", "--output", str(output),
                             "--repo-root", str(self.root)])
        self.assertEqual(code, 1)
        self.assertEqual(json.loads(output.read_text())["status"], "incomplete")
        self.assertIn("head commit is not readable", out.getvalue())

    def test_an_octopus_merge_gates_the_own_lines_and_not_the_merged_branches(self):
        self.commit_upstream(a_edits={"l5": "let up5 = 0\n"})
        self.git("checkout", "-q", "-b", "second", "main")
        self.write("Sources/Fluid/Second.swift", "let s = 1\nlet t = 2\n")
        self.git("add", "-A")
        self.git("commit", "-qm", "second branch")
        self.feature(l15="let own15 = 0\n")
        self.git("merge", "-q", "--no-ff", "-m", "octopus", "upstream", "second")
        self.assertEqual(len(self.git("rev-list", "--parents", "-n", "1", "HEAD").split()), 4)
        entry = self.evaluate(uncovered=[15], others=[self.UPSTREAM, "Sources/Fluid/Second.swift"])
        self.assertEqual((entry["executable"], entry["changedFiles"], entry["mergedHistoryLines"]), (1, 1, 13))
        self.assertEqual(self.asked(), [f"{self.root}/{A}"])

    def test_a_rename_with_an_edit_gates_the_edited_lines_under_the_new_name(self):
        renamed = "Sources/Fluid/Services/Renamed.swift"
        self.commit_upstream()
        self.git("checkout", "-q", "-b", "feature", "main")
        self.git("mv", A, renamed)
        self.write(renamed, a_with(l4="let own4 = 0\n"))
        self.git("add", "-A")
        self.git("commit", "-qm", "rename and edit")
        self.git("merge", "-q", "--no-ff", "-m", "sync", "upstream")
        entry = self.evaluate(uncovered=[4], path=renamed, others=[self.UPSTREAM])
        self.assertEqual((entry["status"], entry["executable"], entry["changedFiles"], entry["mergedHistoryLines"]), ("measured", 1, 1, 10))
        self.assertEqual(self.asked(), [f"{self.root}/{renamed}"])

    def test_a_blame_that_fails_makes_the_entry_incomplete_and_the_gate_fail(self):
        self.feature(l3="let own3 = 0\n")
        real = CLC.subprocess.run

        def failing(command, **options):
            if "blame" in command:
                return subprocess.CompletedProcess(command, 128, "", "fatal: no such path\nmore")
            return real(command, **options)

        with mock.patch.object(CLC.subprocess, "run", failing):
            entry = self.evaluate(covered=[3])
        self.assertEqual(entry["status"], "incomplete")
        self.assertIn("git blame exited 128", entry["reason"])
        self.assertIn("fatal: no such path", entry["reason"])
        self.assertTrue(CLC.gate_failed(entry))
        self.assertEqual(self.fake.calls, [])

    def test_a_blame_that_runs_too_long_or_leaves_a_line_unplaced_is_incomplete(self):
        self.feature(l3="let own3 = 0\n")
        real = CLC.subprocess.run

        def hung(command, **options):
            if "blame" in command:
                raise subprocess.TimeoutExpired(command, options["timeout"])
            return real(command, **options)

        def silent(command, **options):
            if "blame" in command:
                return subprocess.CompletedProcess(command, 0, "", "")
            return real(command, **options)

        with mock.patch.object(CLC.subprocess, "run", hung):
            entry = self.evaluate(covered=[3])
        self.assertEqual(entry["status"], "incomplete")
        self.assertIn("git blame ran longer than", entry["reason"])
        with mock.patch.object(CLC.subprocess, "run", silent):
            entry = self.evaluate(covered=[3])
        self.assertEqual(entry["status"], "incomplete")
        self.assertIn("does not place line 3", entry["reason"])
        self.assertTrue(CLC.gate_failed(entry))

    def test_blame_shares_the_time_budget_of_the_xccov_calls(self):
        with self.assertRaisesRegex(CLC.Incomplete, "time limit of 600 s for the git blame and xccov calls"):
            CLC.blame_owners(str(self.root), "HEAD", A, [1], set(), CLC.Budget(clock=lambda: 5.0, total=0))
        clock = FakeXccov(seconds=0)
        budget = CLC.Budget(clock=clock.clock)
        clock.now = CLC.TOTAL_SECONDS + 1
        with self.assertRaises(CLC.Incomplete):
            budget.remaining("anything")

    def test_blame_output_is_read_with_boundary_and_short_headers(self):
        first, second, third = "a" * 40, "b" * 40, "c" * 40
        out = (f"{first} 1 1 2\nauthor x\nboundary\nfilename f\n\tcode\n{first} 2 2\n\tcode2\n"
               f"{second} 3 3 1\nauthor y\nfilename f\n\t{third} 9 9 1\n{third} 4 4 1\nauthor z\nfilename f\n\tcode4\n")
        with mock.patch.object(CLC, "git", return_value=out) as fake:
            gated, merged = CLC.blame_owners(str(self.root), "base", A, [1, 2, 3, 4], {third}, CLC.Budget())
        self.assertEqual((gated, merged), ([1, 2, 4], [3]))
        command = fake.call_args[0]
        self.assertEqual(command[1:], ("blame", "--porcelain", "-L", "1,4", "base..HEAD", "--", A))

    def test_the_command_line_names_the_merged_history_files(self):
        self.commit_upstream()
        self.git("checkout", "-q", "-b", "feature", "main")
        self.git("merge", "-q", "--no-ff", "-m", "sync", "upstream")
        archive = self.root / "archive"
        archive.mkdir()
        output, entry_file = io.StringIO(), self.root / "entry.json"
        arguments = ["--base", "main", "--archive-dir", str(archive), "--repo-root", str(self.root), "--threshold", "80", "--output", str(entry_file)]
        with contextlib.redirect_stdout(output):
            code = CLC.main(arguments)
        self.assertEqual(code, 0)
        self.assertIn("merged history, not gated: Sources/Fluid/Upstream.swift (10 lines)", output.getvalue())
        self.assertEqual(json.loads(entry_file.read_text())["mergedHistoryLines"], 10)

    def test_the_list_of_merged_history_files_is_capped_and_the_rest_counted(self):
        merged = {f"Sources/Fluid/F{n:03}.swift": n for n in range(1, CLC.FILES_LISTED + 8)}
        rows, omitted = CLC.merged_rows(merged)
        self.assertEqual((len(rows), omitted, rows[0]["lines"]), (CLC.FILES_LISTED, 7, CLC.FILES_LISTED + 7))


class CommandLineTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.directory = Path(directory.name)
        (self.directory / "change.diff").write_text(diff(A, hunk("1", "1,4", ["+1", "+2", "+3", "+4"])))
        (self.directory / "archive").mkdir()
        self.output = self.directory / "entry.json"

    def archive(self, items):
        (self.directory / "archive/a.json").write_text(json.dumps({f"{REPO}/{A}": lines(*items)}))

    def run_main(self, *extra):
        output = io.StringIO()
        arguments = ["--diff-file", str(self.directory / "change.diff"), "--archive-dir", str(self.directory / "archive"),
                     "--repo-root", REPO, "--output", str(self.output), *extra]
        with contextlib.redirect_stdout(output):
            code = CLC.main(arguments)
        return code, output.getvalue()

    def test_a_met_threshold_exits_zero_and_writes_the_entry(self):
        self.archive([(n, True, 1) for n in range(1, 5)])
        code, text = self.run_main("--threshold", "80")
        self.assertEqual(code, 0)
        self.assertIn("4 of 4 changed executable lines covered (100.0%), threshold 80.0%: met", text)
        self.assertEqual(json.loads(self.output.read_text())["passed"], True)

    def test_a_missed_threshold_exits_one_and_lists_the_ranges(self):
        self.archive([(1, True, 1), (2, True, 0), (3, True, 0), (4, True, 0)])
        code, text = self.run_main("--threshold", "80")
        self.assertEqual(code, 1)
        self.assertIn(f"{A}: uncovered lines 2-4", text)

    def test_without_a_threshold_the_exit_code_is_zero_even_for_low_coverage(self):
        self.archive([(1, True, 0)])
        self.assertEqual(self.run_main()[0], 0)

    def test_an_incomplete_measurement_with_a_threshold_exits_one_with_the_reason(self):
        (self.directory / "archive/a.json").write_text("{oops")
        code, text = self.run_main("--threshold", "80")
        self.assertEqual(code, 1)
        self.assertIn("incomplete: unrecognized xccov archive format", text)

    def test_unusable_arguments_exit_two(self):
        with contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(CLC.main(["--threshold", "80"]), 2)
            self.assertEqual(CLC.main(["--archive-dir", str(self.directory), "--threshold", "180"]), 2)
            self.assertEqual(CLC.main(["--diff-file", str(self.directory / "change.diff"), "--archive-dir", str(self.directory / "archive"),
                                       "--output", str(self.directory / "no-folder/out.json")]), 2)

    def test_not_measured_files_are_named_in_the_log(self):
        (self.directory / "archive/a.json").write_text("{}")
        code, text = self.run_main("--threshold", "80")
        self.assertEqual(code, 0)
        self.assertIn(f"not measured (not in the coverage archive): {A}", text)

    def test_the_script_runs_with_python_s_and_without_xcrun(self):
        self.archive([(1, True, 1), (2, True, 0), (3, True, 0), (4, True, 0)])
        done = subprocess.run([sys.executable, "-B", "-S", str(SCRIPT), "--diff-file", str(self.directory / "change.diff"), "--archive-dir",
                               str(self.directory / "archive"), "--repo-root", REPO, "--threshold", "50", "--output", str(self.output)],
                              capture_output=True, text=True, check=False)
        self.assertEqual(done.returncode, 1, done.stderr)
        self.assertEqual(json.loads(self.output.read_text())["percent"], 25.0)

    def test_the_script_is_not_ignored_by_git(self):
        done = subprocess.run(["git", "check-ignore", "--no-index", "-q", "scripts/dev/changed-line-coverage.py"], cwd=ROOT, check=False)
        self.assertEqual(done.returncode, 1, "scripts/dev/changed-line-coverage.py needs a whitelist line in .gitignore")


if __name__ == "__main__":
    unittest.main()
