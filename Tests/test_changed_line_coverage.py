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
                    "mergedHistoryLines", "mergedHistoryFiles", "mergedHistoryFilesOmitted", "hardwareBoundLines", "hardwareBoundTypes",
                    "hardwareBoundNotApplied"):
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


H = "Sources/Fluid/Services/Hard.swift"
HARD = (3, 16)
SOFT = (18, 25)
EXECUTABLE = list(range(6, 16)) + list(range(19, 25))
REASON = "Builds its capture producer inline and needs a real device."


def hard_text(**edits):
    """A file with two column-0 types: Hard on lines 3-16 (its header split over lines 3-5) and Soft on lines 18-25.
    The executable lines are 6-15 and 19-24; hard_text(l7="    let x = 0") replaces a line."""
    rows = ["import Foundation", "", "final class Hard: NSObject,", "    @unchecked Sendable", "{"]
    rows += [f"    let h{n} = {n}" for n in range(6, 16)] + ["}", "", "final class Soft {"]
    rows += [f"    let s{n} = {n}" for n in range(19, 25)] + ["}"]
    return "".join(edits.get(f"l{n}", row) + "\n" for n, row in enumerate(rows, 1))


def entry_for(name="Hard", path=H, reason=REASON, approved="2026-12-11"):
    return {"path": path, "type": name, "reason": reason, "approved": approved}


def registry(*entries, version=1):
    return json.dumps({"version": version, "entries": list(entries)}, indent=1) + "\n"


class TypeRangeTests(unittest.TestCase):
    """The range of a listed type: one column-0 declaration up to the first lone '}', failing strictly otherwise."""

    def test_a_declaration_split_over_lines_runs_to_the_first_lone_closing_brace(self):
        self.assertEqual(CLC.type_range(hard_text(), "Hard"), HARD)
        self.assertEqual(CLC.type_range(hard_text(), "Soft"), SOFT)
        text = "final class T: A,\n    B\n{\n\n    let x = 1\n\tlet y = 2\n    func f() {\n{\n    }\n    }\n}\nfinal class Other {\n}\n"
        self.assertEqual(CLC.type_range(text, "T"), (1, 11))
        # A second lone "{" leaves the braces open on the first lone "}": the range is refused, never widened.
        unbalanced = "final class T: A,\n    B\n{\n\n    let x = 1\n\tlet y = 2\n{\n}\nfinal class Other {\n}\n"
        self.assertEqual(CLC.type_range(unbalanced, "T"),
                         "the braces of T from line 1 do not balance on its lone closing brace on line 8: the range is not well formed")

    def test_an_indented_closing_brace_cannot_widen_the_range_into_an_indented_type_after_it(self):
        # Both texts are valid Swift: T ends on line 3 (and on line 1), and the indented Next would otherwise be cut.
        indented = "final class T {\n    let a = 1\n    }\n    final class Next {\n        func logic() -> Int { 1 }\n}\n"
        self.assertEqual(CLC.type_range(indented, "T"),
                         "the braces of T close on line 3 before the lone closing brace on line 6: the range is not well formed")
        one_line = "struct T {}\n    final class Next {\n        func logic() -> Int { 1 }\n}\n"
        self.assertEqual(CLC.type_range(one_line, "T"),
                         "the braces of T close on line 1 before the lone closing brace on line 4: the range is not well formed")
        self.assertEqual(CLC.type_range("final class T: A,\n    B\n    }\n{\n}\n", "T"),
                         "line 3 closes more braces than the range of T from line 1 opened: the range is not well formed")

    def test_attributes_modifiers_and_generics_match_and_a_longer_name_or_a_comment_does_not(self):
        text = "@available(macOS 14, *) private final nonisolated class T<U>: X {\n    let a = 1\n}\n"
        self.assertEqual(CLC.type_range(text, "T"), (1, 3))
        for keyword in ("struct", "actor", "enum", "@MainActor public class", "fileprivate indirect enum"):
            self.assertEqual(CLC.type_range(f"{keyword} T {{\n    case a\n}}\n", "T"), (1, 3), keyword)
        self.assertEqual(CLC.type_range("// final class T {\nfinal class TProxy {\n}\n", "T"), "no declaration of T starts at column 0")

    def test_an_extension_a_name_on_the_next_line_or_a_nested_type_is_no_declaration(self):
        for text in ("extension T {\n    func f() {}\n}\n", "final class\nT {\n}\n", "enum Outer {\n    final class T {\n    }\n}\n",
                     "protocol T {\n}\n", "func T() {\n}\n"):
            self.assertEqual(CLC.type_range(text, "T"), "no declaration of T starts at column 0", text)

    def test_two_declarations_are_refused_with_their_lines(self):
        branches = "#if os(macOS)\nfinal class T {\n}\n#else\nfinal class T {\n}\n#endif\n"
        self.assertEqual(CLC.type_range(branches, "T"), "2 declarations of T start at column 0 (lines 2, 5)")
        commented = "/*\nfinal class T {\n}\n*/\nfinal class T {\n}\n"
        self.assertEqual(CLC.type_range(commented, "T"), "2 declarations of T start at column 0 (lines 2, 5)")

    def test_a_column_0_line_that_is_not_a_lone_brace_makes_the_range_not_well_formed(self):
        cases = (("final class T {\n    let a = 1\n} // T\nfinal class Other {\n    let b = 2\n}\n", 3),
                 ("final class T {\n    let a = 1\n }\nfinal class Other {\n    let b = 2\n}\n", 4),
                 ("/*\nfinal class T {\n    let a = 1\n*/\nfinal class Other {\n}\n", 4),
                 ("final class T {\n#if DEBUG\n    let a = 1\n#endif\n}\n", 2),
                 ("final class T {\n// note\n    let a = 1\n}\n", 2))
        for text, line in cases:
            found = CLC.type_range(text, "T")
            self.assertIsInstance(found, str, text)
            self.assertIn(f"line {line} is at column 0 inside the range of T", found)
            self.assertIn("not well formed", found)
        self.assertEqual(CLC.type_range("final class T {\n    let a = 1\n", "T"), "the range of T from line 1 has no closing brace at column 0")

    def test_a_brace_at_column_0_inside_a_string_ends_the_range_early_and_never_widens_it(self):
        text = 'final class T {\n    let s = """\n}\n"""\n    let after = 1\n}\n'
        self.assertEqual(CLC.type_range(text, "T"), (1, 3))

    def test_crlf_and_a_missing_final_newline_give_the_same_range(self):
        text = "let a = 1\nfinal class T {\n    let b = 2\n}\nlet c = 3\n"
        self.assertEqual(CLC.type_range(text, "T"), (2, 4))
        self.assertEqual(CLC.type_range(text.replace("\n", "\r\n"), "T"), (2, 4))
        self.assertEqual(CLC.type_range(text.rstrip("\n").replace("let c = 3", "").rstrip("\n"), "T"), (2, 4))

    def test_lines_are_counted_on_newlines_only(self):
        # str.splitlines would also break on a form feed, a line separator or a lone carriage return and shift the range.
        text = 'let s = "a\x0cb c\rd"\nfinal class T {\n    let t = "\x0c"\n}\n'
        self.assertEqual(CLC.type_range(text, "T"), (2, 4))


class RegistryFormatTests(unittest.TestCase):
    def test_the_documented_format_is_read(self):
        entries = CLC.registry_entries(registry(entry_for(), entry_for("Soft")))
        self.assertEqual(entries, [entry_for(), entry_for("Soft")])
        self.assertEqual(CLC.registry_entries(registry()), [])

    def test_every_other_format_is_refused_with_the_reason(self):
        good = entry_for()
        cases = (("not json", "Expecting value"),
                 ('{"version": 1, "version": 1, "entries": []}', "duplicate keys: version"),
                 (json.dumps({"version": 1, "entries": [good]}).replace('"type": "Hard"', '"type": "Hard", "type": "Soft"'), "duplicate keys: type"),
                 (registry(good, version=2), "version is 2"), (registry(good, version=True), "version is True"),
                 (json.dumps({"version": 1, "entries": [], "owner": "x"}), "exactly the keys version and entries"),
                 (json.dumps([good]), "exactly the keys version and entries"),
                 (json.dumps({"version": 1, "entries": {}}), "entries is not a list"),
                 (registry({**good, "constructs": ["SCStream("]}), "entry 0 must be an object with exactly the keys"),
                 (registry({key: value for key, value in good.items() if key != "type"}), "exactly the keys path, type, reason, approved"),
                 (registry({key: value for key, value in good.items() if key != "reason"}), "exactly the keys"),
                 (registry({**good, "reason": "  "}), "entry 0: reason is empty"),
                 (registry({**good, "path": "Tests/Hard.swift"}), "is not a .swift file under Sources/"),
                 (registry({**good, "path": "Sources/Fluid/Hard.m"}), "is not a .swift file under Sources/"),
                 (registry({**good, "path": "Sources/../Hard.swift"}), "is not a .swift file under Sources/"),
                 (registry({**good, "type": "Hard.Inner"}), "is not an identifier"),
                 (registry({**good, "type": 3}), "is not an identifier"),
                 (registry({**good, "approved": "2026-13-01"}), "is not a date"),
                 (registry({**good, "approved": "11.12.2026"}), "is not a date"),
                 (registry(good, {**good, "reason": "other"}), "entry 1: Sources/Fluid/Services/Hard.swift Hard is listed twice"))
        for text, reason in cases:
            with self.assertRaises(ValueError, msg=text) as caught:
                CLC.registry_entries(text)
            self.assertIn(reason, str(caught.exception), text)


class HardwareBoundRepoTests(RepoCase):
    """The list in a real repository: an entry applies only when the identical entry is at --base and at HEAD."""

    def setUp(self):
        super().setUp()
        self.write(H, hard_text())
        self.git("add", "-A")
        self.git("commit", "-qm", "hard")

    def list_on_main(self, text):
        self.git("checkout", "-q", "main")
        self.write(CLC.REGISTRY, text)
        self.git("add", "-A")
        self.git("commit", "-qm", "list")

    def feature(self, registry_text=None, start="main", **edits):
        self.git("checkout", "-q", "-b", "feature", start)
        self.write(H, hard_text(**edits))
        if registry_text is not None:
            self.write(CLC.REGISTRY, registry_text)
        self.git("add", "-A")
        self.git("commit", "-qm", "own")

    def evaluate(self, covered=(), others=(), threshold=80):
        """The entry through a fake xccov that holds Hard.swift (executable lines 6-15 and 19-24, covered as given) and
        the other files (lines 1-20, none covered). Every git call is recorded in self.gits."""
        bundle = self.root / "t.xcresult"
        bundle.mkdir(exist_ok=True)
        files, names = {}, []
        for path, items in [(H, [(n, True, 1 if n in covered else 0) for n in EXECUTABLE])] + [(path, [(n, True, 0) for n in range(1, 21)]) for path in others]:
            absolute = f"{self.root}/{path}"
            names.append(absolute)
            files[absolute] = (0, json.dumps({absolute: lines(*items)}), "")
        self.fake = FakeXccov("\n".join(names) + "\n", files)
        self.gits = []
        real = CLC.git

        def recording(root, *arguments, **options):
            self.gits.append(arguments)
            return real(root, *arguments, **options)

        with mock.patch.object(CLC, "git", recording):
            return CLC.evaluate("main", threshold, str(self.root), str(bundle), run=self.fake, clock=self.fake.clock)

    def asked(self):
        return [call[0][call[0].index("--file") + 1] for call in self.fake.calls if "--file" in call[0]]

    def test_without_a_list_nothing_changes_and_nothing_is_incomplete(self):
        self.feature(l7="    let own7 = 0", l20="    let own20 = 0")
        entry = self.evaluate(covered=[20])
        self.assertEqual((entry["status"], entry["executable"], entry["covered"], entry["passed"]), ("measured", 2, 1, False))
        self.assertEqual((entry["hardwareBoundLines"], entry["hardwareBoundTypes"], entry["hardwareBoundNotApplied"]), (0, [], []))
        self.assertEqual(CLC.describe(entry), "1 of 2 changed executable lines covered (50.0%), threshold 80%: not met")
        self.assertEqual([call[0] for call in self.gits if call[0] in ("ls-tree", "show")], ["ls-tree", "ls-tree"])

    def test_an_entry_on_the_base_and_at_head_cuts_its_changed_lines(self):
        self.list_on_main(registry(entry_for()))
        self.feature(l7="    let own7 = 0", l8="    let own8 = 0", l20="    let own20 = 0")
        entry = self.evaluate(covered=[20])
        self.assertEqual((entry["status"], entry["executable"], entry["covered"], entry["percent"], entry["passed"]), ("measured", 1, 1, 100.0, True))
        self.assertEqual(entry["hardwareBoundLines"], 2)
        self.assertEqual(entry["hardwareBoundTypes"], [{"path": H, "type": "Hard", "lines": 2, "ranges": [[7, 8]], "reason": REASON}])
        self.assertEqual(entry["hardwareBoundNotApplied"], [])
        self.assertEqual(entry["files"], [{"path": H, "executable": 1, "covered": 1, "uncovered": []}])
        self.assertEqual(entry["changedFiles"], 1)
        self.assertEqual(CLC.describe(entry), "1 of 1 changed executable lines covered (100.0%), threshold 80%: met "
                                              "(2 changed executable lines in 1 hardware-bound type were not gated and no test executes them)")
        self.assertEqual(self.asked(), [f"{self.root}/{H}"], "the evidence comes from the one xccov call of the file")

    def test_an_entry_only_at_head_is_not_applied_and_its_lines_are_gated(self):
        self.feature(registry(entry_for()), l7="    let own7 = 0")
        entry = self.evaluate()
        self.assertEqual((entry["status"], entry["executable"], entry["covered"], entry["hardwareBoundLines"]), ("measured", 1, 0, 0))
        self.assertEqual(entry["hardwareBoundNotApplied"], [{"path": H, "type": "Hard", "why": (
            "in Tests/changed-line-hardware-bound.json at HEAD but not at the base main; a new entry applies only after the pull request that "
            "adds it is merged")}])
        self.assertTrue(CLC.gate_failed(entry))

    def test_an_entry_removed_or_edited_in_the_change_is_not_applied(self):
        self.list_on_main(registry(entry_for()))
        self.git("checkout", "-q", "-b", "feature", "main")
        self.git("rm", "-q", CLC.REGISTRY)
        self.write(H, hard_text(l7="    let own7 = 0"))
        self.git("commit", "-qam", "drop the entry")
        entry = self.evaluate()
        self.assertEqual((entry["executable"], entry["hardwareBoundLines"]), (1, 0))
        self.assertEqual(entry["hardwareBoundNotApplied"], [{"path": H, "type": "Hard", "why": (
            "in Tests/changed-line-hardware-bound.json at the base main but not at HEAD (removed in this change, or the branch is behind the base)")}])
        edited = ("the entry differs from the one in Tests/changed-line-hardware-bound.json at the base main; an edited entry applies only after it is merged")
        for change in (dict(reason="A new reason."), dict(approved="2026-12-10")):
            self.write(CLC.REGISTRY, registry(entry_for(**change)))
            self.git("add", "-A")
            self.git("commit", "-qm", "edit the entry")
            entry = self.evaluate()
            self.assertEqual((entry["executable"], entry["hardwareBoundLines"]), (1, 0), change)
            self.assertEqual(entry["hardwareBoundNotApplied"], [{"path": H, "type": "Hard", "why": edited}], change)

    def test_a_list_merged_into_the_base_after_the_branch_forked_is_named_by_state(self):
        # The branch is behind the base: it never removed the entry, so the reason must not say it did.
        self.feature(l7="    let own7 = 0")
        self.list_on_main(registry(entry_for()))
        self.git("checkout", "-q", "feature")
        entry = self.evaluate()
        self.assertEqual((entry["executable"], entry["hardwareBoundLines"]), (1, 0))
        self.assertEqual(entry["hardwareBoundNotApplied"], [{"path": H, "type": "Hard", "why": (
            "in Tests/changed-line-hardware-bound.json at the base main but not at HEAD (removed in this change, or the branch is behind the base)")}])

    def test_the_listed_file_is_read_as_bytes_so_a_lone_carriage_return_does_not_shift_the_range(self):
        # git and xccov count lines on "\n" only. Text mode would read each lone "\r" as a line break and move Hard to 8-21.
        returns = "import Foundation // a\rb\rc\rd\re\rf"
        self.list_on_main(registry(entry_for()))
        self.write(H, hard_text(l1=returns))
        self.git("commit", "-qam", "carriage returns on the base")
        self.feature(l1=returns, l7="    let own7 = 0")
        self.assertEqual(CLC.parse_diff(CLC.git_changes(str(self.root), "main")[1]), {H: [7]}, "the lone carriage returns stay out of the diff")
        self.assertIn(b"\r", (self.root / H).read_bytes())
        entry = self.evaluate()
        self.assertEqual((entry["executable"], entry["hardwareBoundLines"], entry["hardwareBoundNotApplied"]), (0, 1, []))
        self.assertEqual(entry["hardwareBoundTypes"][0]["ranges"], [[7, 7]])

    def test_a_listed_type_that_ran_but_has_no_changed_line_gives_no_row_and_cuts_nothing(self):
        self.list_on_main(registry(entry_for()))
        self.feature(l20="    let own20 = 0")
        entry = self.evaluate(covered=[12])
        self.assertEqual((entry["executable"], entry["covered"], entry["hardwareBoundLines"]), (1, 0, 0))
        self.assertEqual((entry["hardwareBoundTypes"], entry["hardwareBoundNotApplied"]), ([], []))
        self.assertEqual(entry["files"][0]["uncovered"], [[20, 20]])

    def test_the_list_is_read_at_the_base_revision_and_not_at_the_merge_base(self):
        # The branch forked before the list was merged into main, and carries the identical entry itself.
        self.feature(registry(entry_for()), l7="    let own7 = 0")
        self.list_on_main(registry(entry_for()))
        self.git("checkout", "-q", "feature")
        merge_base = self.git("merge-base", "main", "HEAD").strip()
        self.assertEqual(self.git("ls-tree", merge_base, "--", CLC.REGISTRY), "")
        entry = self.evaluate()
        self.assertEqual((entry["mergeBase"], entry["executable"], entry["hardwareBoundLines"], entry["passed"]), (merge_base, 0, 1, True))
        self.assertIn(("ls-tree", "main", "--", CLC.REGISTRY), self.gits)

    def test_an_uncommitted_list_is_ignored(self):
        self.list_on_main(registry(entry_for()))
        self.feature(l7="    let own7 = 0")
        self.write(CLC.REGISTRY, registry())
        self.assertEqual(self.evaluate()["hardwareBoundLines"], 1)
        self.git("checkout", "-q", "-f", "main")
        self.git("branch", "-q", "-D", "feature")
        self.git("rm", "-q", CLC.REGISTRY)
        self.git("commit", "-qm", "no list")
        self.feature(l7="    let own7 = 0")
        self.write(CLC.REGISTRY, registry(entry_for()))
        entry = self.evaluate()
        self.assertEqual((entry["executable"], entry["hardwareBoundLines"], entry["hardwareBoundNotApplied"]), (1, 0, []))

    def test_a_list_that_cannot_be_read_applies_nothing_and_says_which_copy(self):
        self.list_on_main('{"version": 1, "version": 1, "entries": []}\n')
        self.feature(l7="    let own7 = 0")
        entry = self.evaluate()
        self.assertEqual((entry["status"], entry["executable"], entry["hardwareBoundLines"]), ("measured", 1, 0))
        self.assertEqual(entry["hardwareBoundNotApplied"], [{"path": CLC.REGISTRY, "type": None, "why": (
            "the copy at the base main cannot be read, so no entry applies: duplicate keys: version")}])
        self.git("checkout", "-q", "-f", "main")
        self.git("branch", "-q", "-D", "feature")
        self.write(CLC.REGISTRY, registry(entry_for()))
        self.git("commit", "-qam", "valid list")
        self.feature("{oops", l7="    let own7 = 0")
        entry = self.evaluate()
        self.assertEqual(entry["executable"], 1)
        self.assertEqual(len(entry["hardwareBoundNotApplied"]), 1)
        self.assertTrue(entry["hardwareBoundNotApplied"][0]["why"].startswith("the copy at HEAD cannot be read, so no entry applies: Expecting"))

    def test_a_type_that_ran_in_the_tests_is_not_applied_and_its_lines_are_gated(self):
        self.list_on_main(registry(entry_for()))
        self.feature(l7="    let own7 = 0", l8="    let own8 = 0")
        entry = self.evaluate(covered=[12])
        self.assertEqual((entry["executable"], entry["covered"], entry["hardwareBoundLines"], entry["passed"]), (2, 0, 0, False))
        self.assertEqual(entry["files"][0]["uncovered"], [[7, 8]])
        self.assertEqual(entry["hardwareBoundNotApplied"], [{"path": H, "type": "Hard", "why": (
            "1 line of its range 3-16 ran in the XCTest step (first 12): the type is reachable from tests, so remove its entry from "
            "Tests/changed-line-hardware-bound.json")}])
        self.assertIn("2 lines of its range 3-16 ran in the XCTest step (first 6)", self.evaluate(covered=[6, 15])["hardwareBoundNotApplied"][0]["why"])

    def test_a_change_without_gated_lines_reads_no_list(self):
        self.list_on_main(registry(entry_for()))
        self.git("checkout", "-q", "-b", "upstream", "main")
        self.write(H, hard_text(l9="    let up9 = 0"))
        self.git("commit", "-qam", "upstream")
        self.git("checkout", "-q", "-b", "feature", "main")
        self.git("merge", "-q", "--no-ff", "-m", "sync", "upstream")
        entry = self.evaluate()
        self.assertEqual((entry["executable"], entry["mergedHistoryLines"], entry["hardwareBoundLines"], entry["hardwareBoundNotApplied"]), (0, 1, 0, []))
        self.assertEqual([call for call in self.gits if call[0] in ("ls-tree", "show")], [])
        self.assertEqual(self.fake.calls, [])

    def test_merged_history_in_a_listed_range_stays_merged_history_and_a_merged_only_file_is_not_read(self):
        self.list_on_main(registry(entry_for()))
        self.git("checkout", "-q", "-b", "upstream", "main")
        self.write(H, hard_text(l9="    let up9 = 0"))
        self.git("commit", "-qam", "upstream")
        self.feature(l7="    let own7 = 0")
        self.git("merge", "-q", "--no-ff", "-m", "sync", "upstream")
        entry = self.evaluate()
        self.assertEqual((entry["executable"], entry["hardwareBoundLines"], entry["mergedHistoryLines"]), (0, 1, 1))
        self.assertEqual(entry["hardwareBoundTypes"][0]["ranges"], [[7, 7]])
        self.git("checkout", "-q", "-f", "main")
        self.git("checkout", "-q", "-b", "second", "main")
        self.write(A, a_with(l3="let own3 = 0\n"))
        self.git("commit", "-qam", "own A")
        self.git("merge", "-q", "--no-ff", "-m", "sync", "upstream")
        entry = self.evaluate(others=[A])
        self.assertEqual((entry["executable"], entry["hardwareBoundLines"], entry["mergedHistoryLines"], entry["hardwareBoundNotApplied"]), (1, 0, 1, []))
        self.assertEqual(self.asked(), [f"{self.root}/{A}"])
        self.assertNotIn(("show", f"HEAD:{H}"), self.gits)

    def test_a_listed_file_whose_change_misses_the_listed_types_reads_the_file_once_and_stays_as_before(self):
        self.list_on_main(registry(entry_for()))
        self.feature(l20="    let own20 = 0")
        entry = self.evaluate()
        self.assertEqual((entry["executable"], entry["hardwareBoundLines"], entry["hardwareBoundTypes"], entry["hardwareBoundNotApplied"]), (1, 0, [], []))
        self.assertEqual(self.gits.count(("show", f"HEAD:{H}")), 1)
        self.assertEqual(self.asked(), [f"{self.root}/{H}"])


class HardwareBoundOfflineTests(unittest.TestCase):
    """The offline mode reads the list and the files under --repo-root: the accounting, the headline and the command line."""

    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name).resolve()
        (self.root / "archive").mkdir()
        self.place(H, hard_text())
        self.place(CLC.REGISTRY, registry(entry_for(), entry_for("Soft")))

    def place(self, path, text):
        target = self.root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text)

    def save(self, covered=(), executable=EXECUTABLE, others=()):
        """The saved xccov output: Hard.swift with the given executable and covered lines, and other files (lines 1-20, the
        first half covered)."""
        data = {f"{self.root}/{H}": lines(*[(n, True, 1 if n in covered else 0) for n in executable])}
        for path in others:
            data[f"{self.root}/{path}"] = lines(*[(n, True, 1 if n <= 10 else 0) for n in range(1, 21)])
        (self.root / "archive/a.json").write_text(json.dumps(data))

    def change(self, changes):
        text = "".join(diff(path, *[hunk(str(n), str(n), ["-x", "+y"]) for n in numbers]) for path, numbers in changes.items())
        (self.root / "change.diff").write_text(text)
        return str(self.root / "change.diff")

    def evaluate(self, changes, threshold=80):
        return CLC.evaluate("origin/main", threshold, str(self.root), archive_dir=str(self.root / "archive"), diff_file=self.change(changes))

    def test_a_change_like_pull_request_245_gates_only_the_lines_outside_the_listed_types(self):
        self.save(others=[A])
        entry = self.evaluate({H: [7, 8, 20], A: [1, 2, 3, 4, 11]})
        self.assertEqual((entry["executable"], entry["covered"], entry["percent"], entry["passed"]), (5, 4, 80.0, True))
        self.assertEqual(entry["hardwareBoundLines"], 3)
        self.assertEqual(entry["hardwareBoundTypes"], [{"path": H, "type": "Hard", "lines": 2, "ranges": [[7, 8]], "reason": REASON},
                                                       {"path": H, "type": "Soft", "lines": 1, "ranges": [[20, 20]], "reason": REASON}])
        self.assertEqual(entry["files"], [{"path": A, "executable": 5, "covered": 4, "uncovered": [[11, 11]]}])
        self.assertEqual(entry["changedFiles"], 2)
        (self.root / CLC.REGISTRY).unlink()
        without = self.evaluate({H: [7, 8, 20], A: [1, 2, 3, 4, 11]})
        self.assertEqual((without["executable"], without["covered"], without["passed"], without["hardwareBoundLines"]), (8, 4, False, 0))

    def test_when_every_gated_line_is_hardware_bound_the_headline_says_nothing_is_left(self):
        self.save()
        entry = self.evaluate({H: [7, 20]})
        self.assertEqual((entry["executable"], entry["covered"], entry["percent"], entry["passed"], entry["changedFiles"], entry["files"]),
                         (0, 0, None, True, 1, []))
        self.assertEqual(CLC.describe(entry), "no changed executable lines left to gate under Sources/ "
                                              "(2 changed executable lines in 2 hardware-bound types were not gated and no test executes them)")
        one = self.evaluate({H: [7]})
        self.assertEqual(CLC.describe(one), "no changed executable lines left to gate under Sources/ "
                                            "(1 changed executable line in 1 hardware-bound type was not gated and no test executes it)")
        mobile = self.evaluate({H: [7], M: [1]})
        self.assertEqual((mobile["notMeasured"], mobile["changedFiles"]), ([M], 2))
        self.assertTrue(CLC.describe(mobile).startswith("no changed executable lines left to gate under Sources/ (1 changed"))

    def test_lines_of_a_range_that_are_not_executable_cut_nothing(self):
        self.save(executable=[n for n in EXECUTABLE if n not in (7, 8)])
        entry = self.evaluate({H: [3, 4, 5, 7, 8, 16]})
        self.assertEqual((entry["executable"], entry["hardwareBoundLines"], entry["hardwareBoundTypes"], entry["hardwareBoundNotApplied"]), (0, 0, [], []))
        self.assertEqual(CLC.describe(entry), "no changed executable lines under Sources/")

    def test_the_declaration_and_the_closing_brace_belong_to_the_range_for_the_cut_and_for_the_evidence(self):
        executable = [3, 16] + EXECUTABLE
        self.save(executable=executable)
        entry = self.evaluate({H: [3, 16]})
        self.assertEqual((entry["executable"], entry["hardwareBoundLines"]), (0, 2))
        self.assertEqual(entry["hardwareBoundTypes"][0]["ranges"], [[3, 3], [16, 16]])
        for ran in (3, 16):
            self.save(covered=[ran], executable=executable)
            entry = self.evaluate({H: [7]})
            self.assertEqual((entry["executable"], entry["hardwareBoundLines"]), (1, 0), ran)
            self.assertEqual(entry["hardwareBoundNotApplied"], [{"path": H, "type": "Hard", "why": (
                f"1 line of its range 3-16 ran in the XCTest step (first {ran}): the type is reachable from tests, so remove its entry from "
                "Tests/changed-line-hardware-bound.json")}], ran)

    def test_a_list_nested_too_deeply_to_parse_applies_nothing_and_keeps_the_measurement(self):
        self.save()
        with mock.patch.object(CLC, "strict_json", side_effect=RecursionError("maximum recursion depth exceeded")):
            entry = self.evaluate({H: [7]})
        self.assertEqual((entry["status"], entry["executable"], entry["hardwareBoundLines"], entry["passed"]), ("measured", 1, 0, False))
        self.assertEqual(entry["hardwareBoundNotApplied"], [{"path": CLC.REGISTRY, "type": None, "why": (
            "the copy at the repository root cannot be read, so no entry applies: maximum recursion depth exceeded")}])

    def test_a_listed_type_without_a_well_formed_range_is_not_applied(self):
        self.save()
        cases = ((hard_text(l3="extension Hard {", l4="    // split", l5="    // header"), "no declaration of Hard starts at column 0"),
                 (hard_text(l18="final class Hard {"), "2 declarations of Hard start at column 0 (lines 3, 18)"),
                 (hard_text(l16="} // Hard"), "line 16 is at column 0 inside the range of Hard from line 3"))
        for text, why in cases:
            self.place(H, text)
            entry = self.evaluate({H: [7, 20]})
            rows = [row for row in entry["hardwareBoundNotApplied"] if row["type"] == "Hard"]
            self.assertEqual(len(rows), 1, text)
            self.assertIn(why, rows[0]["why"])
            self.assertTrue(rows[0]["why"].endswith(f"in {H}"))
            # Line 7 of Hard stays gated; line 20 is cut by Soft unless the second declaration of Hard replaced Soft's.
            self.assertEqual(entry["executable"], 1 if "2 declarations" not in why else 2, why)
            self.assertNotIn("Hard", [row["type"] for row in entry["hardwareBoundTypes"]])

    def test_a_missing_or_unreadable_list_offline(self):
        self.save()
        (self.root / CLC.REGISTRY).unlink()
        entry = self.evaluate({H: [7]})
        self.assertEqual((entry["executable"], entry["hardwareBoundLines"], entry["hardwareBoundNotApplied"]), (1, 0, []))
        self.place(CLC.REGISTRY, registry(entry_for(), version=3))
        entry = self.evaluate({H: [7]})
        self.assertEqual((entry["status"], entry["executable"], entry["hardwareBoundLines"]), ("measured", 1, 0))
        self.assertEqual(entry["hardwareBoundNotApplied"], [{"path": CLC.REGISTRY, "type": None, "why": (
            "the copy at the repository root cannot be read, so no entry applies: version is 3, expected 1")}])

    def test_the_ranges_of_a_type_are_capped_and_the_rest_counted(self):
        body = "".join(f"    let b{n} = {n}\n" for n in range(2, 122))
        self.place(H, "final class Hard {\n" + body + "}\n")
        odd = list(range(3, 122, 2))
        self.save(executable=odd)
        entry = self.evaluate({H: list(range(2, 122))})
        row = entry["hardwareBoundTypes"][0]
        self.assertEqual((row["lines"], len(row["ranges"]), row["rangesOmitted"]), (60, CLC.RANGES_PER_FILE, 60 - CLC.RANGES_PER_FILE))
        self.assertEqual(list(row), ["path", "type", "lines", "ranges", "rangesOmitted", "reason"])

    def test_overlapping_ranges_count_each_line_once(self):
        self.save()
        archive = CLC.FolderArchive(self.root / "archive", str(self.root))
        hardware = {H: [(3, 10, "Outer", "r"), (6, 16, "Inner", "r")]}
        executable, covered, files, skipped, bound = CLC.measure({H: [7, 8, 12, 20]}, archive, str(self.root), hardware)
        self.assertEqual((executable, covered, bound["hardwareBoundLines"]), (1, 0, 3))
        self.assertEqual([(row["type"], row["lines"]) for row in bound["hardwareBoundTypes"]], [("Outer", 2), ("Inner", 3)])

    def test_each_changed_file_is_still_asked_once_by_xccov(self):
        bundle = self.root / "t.xcresult"
        bundle.mkdir()
        files = {f"{self.root}/{path}": (0, json.dumps({f"{self.root}/{path}": lines(*[(n, True, 0) for n in EXECUTABLE])}), "") for path in (H, A)}
        fake = FakeXccov("\n".join(files) + "\n", files)
        entry = CLC.evaluate("origin/main", 80, str(self.root), str(bundle), diff_file=self.change({H: [7, 20], A: [6]}), run=fake, clock=fake.clock)
        self.assertEqual((entry["executable"], entry["hardwareBoundLines"]), (1, 2))
        self.assertEqual([call[0][6] for call in fake.calls if "--file" in call[0]], [f"{self.root}/{A}", f"{self.root}/{H}"])

    def test_incomplete_entries_carry_the_new_keys_with_empty_values(self):
        entry = CLC.evaluate("origin/main", 80, str(self.root), "/no/such.xcresult", diff_file=self.change({H: [7]}))
        self.assertEqual(entry["status"], "incomplete")
        self.assertEqual((entry["hardwareBoundLines"], entry["hardwareBoundTypes"], entry["hardwareBoundNotApplied"]), (0, [], []))
        self.assertEqual(CLC.describe(entry), "incomplete: the test result bundle is missing: /no/such.xcresult")

    def run_main(self, changes, *extra):
        output = io.StringIO()
        arguments = ["--diff-file", self.change(changes), "--archive-dir", str(self.root / "archive"), "--repo-root", str(self.root),
                     "--output", str(self.root / "entry.json"), *extra]
        with contextlib.redirect_stdout(output):
            code = CLC.main(arguments)
        return code, output.getvalue()

    def test_the_command_line_names_every_type_and_every_entry_that_was_not_applied(self):
        self.save(covered=[20], others=[A])
        self.place(A, a_with())
        self.place(CLC.REGISTRY, registry(entry_for(), entry_for("Soft"), entry_for("Gone", path=A)))
        code, text = self.run_main({H: [7, 20], A: [1, 2, 3, 11]}, "--threshold", "80")
        self.assertEqual(code, 0)
        self.assertEqual(text.splitlines(), [
            "changed-line-coverage: 4 of 5 changed executable lines covered (80.0%), threshold 80.0%: met "
            "(1 changed executable line in 1 hardware-bound type was not gated and no test executes it)",
            f"  {A}: uncovered lines 11",
            f"  hardware-bound, not gated: {H} Hard (1 line: 7)",
            f"  hardware-bound entry not applied, its lines are gated: {A} Gone: no declaration of Gone starts at column 0 in {A}",
            f"  hardware-bound entry not applied, its lines are gated: {H} Soft: 1 line of its range 18-25 ran in the XCTest step (first 20): "
            "the type is reachable from tests, so remove its entry from Tests/changed-line-hardware-bound.json"])
        self.assertEqual(json.loads((self.root / "entry.json").read_text())["hardwareBoundNotApplied"][0]["type"], "Gone")

    def test_the_cut_decides_the_exit_code(self):
        self.save(covered=[20], others=[A])
        self.place(CLC.REGISTRY, registry(entry_for()))
        code, text = self.run_main({H: [7, 8, 9, 20]}, "--threshold", "80")
        self.assertEqual(code, 0)
        self.assertEqual(text.splitlines(), [
            "changed-line-coverage: 1 of 1 changed executable lines covered (100.0%), threshold 80.0%: met "
            "(3 changed executable lines in 1 hardware-bound type were not gated and no test executes them)",
            f"  hardware-bound, not gated: {H} Hard (3 lines: 7-9)"])
        code, text = self.run_main({H: [7, 8, 9, 20], A: [11, 12]}, "--threshold", "80")
        self.assertEqual(code, 1)
        self.assertIn("1 of 3 changed executable lines covered (33.3%), threshold 80.0%: not met (3 changed executable lines", text)

    def test_a_change_outside_the_listed_types_prints_and_records_what_it_did_before(self):
        self.save(others=[A])
        changes = {A: [1, 11, 12], H: [1, 2]}
        code, with_list = self.run_main(changes, "--threshold", "80")
        entry = json.loads((self.root / "entry.json").read_text())
        (self.root / CLC.REGISTRY).unlink()
        same_code, without_list = self.run_main(changes, "--threshold", "80")
        self.assertEqual((code, with_list), (same_code, without_list))
        self.assertEqual(entry, json.loads((self.root / "entry.json").read_text()))
        self.assertEqual(with_list, f"changed-line-coverage: 1 of 3 changed executable lines covered (33.3%), threshold 80.0%: not met\n"
                                    f"  {A}: uncovered lines 11-12\n")
        self.assertEqual((entry["hardwareBoundLines"], entry["hardwareBoundTypes"], entry["hardwareBoundNotApplied"]), (0, [], []))

    def test_the_entry_keeps_its_documented_keys_in_order(self):
        self.save()
        entry = self.evaluate({H: [7]})
        self.assertEqual(list(entry), ["version", "status", "base", "mergeBase", "threshold", "executable", "covered", "percent", "passed",
                                       "changedFiles", "notMeasured", "files", "filesOmitted", "mergedHistoryLines", "mergedHistoryFiles",
                                       "mergedHistoryFilesOmitted", "hardwareBoundLines", "hardwareBoundTypes", "hardwareBoundNotApplied"])
        json.dumps(entry)


class RepositoryListTests(unittest.TestCase):
    """The checked-in list, read from the working tree only, so it also runs on a checkout without history."""

    def test_the_checked_in_list_is_valid_and_every_listed_type_has_a_well_formed_range(self):
        entries = CLC.registry_entries((ROOT / CLC.REGISTRY).read_text())
        self.assertTrue(entries)
        for entry in entries:
            source = ROOT / entry["path"]
            self.assertTrue(source.is_file(), entry["path"])
            found = CLC.type_range(source.read_bytes().decode("utf-8", "replace"), entry["type"])
            self.assertIsInstance(found, tuple, f"{entry['path']} {entry['type']}: {found}")

    def test_the_list_is_not_ignored_by_git(self):
        done = subprocess.run(["git", "check-ignore", "--no-index", "-q", CLC.REGISTRY], cwd=ROOT, check=False)
        self.assertEqual(done.returncode, 1, f"{CLC.REGISTRY} must be versioned")


if __name__ == "__main__":
    unittest.main()
