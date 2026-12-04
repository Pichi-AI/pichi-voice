"""Portable regressions for scripts/dev/probe-timings.py, which rebuilds the table that splits the CI probes."""
import contextlib
import importlib.util
import io
import json
from pathlib import Path
import sys
import tempfile
import unittest

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("probe_timings", ROOT / "scripts/dev/probe-timings.py")
TIMINGS = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = TIMINGS
SPEC.loader.exec_module(TIMINGS)
LOGS = ROOT / "Tests/Fixtures/probe-timings"
FIRST, SECOND, FAILED, OTHER_HALF = (str(LOGS / name) for name in ("1001-2001.txt", "1002-2002.txt", "1003-2003.txt", "1004-2004.txt"))


class ProbeTimingsTests(unittest.TestCase):
    def test_the_receipt_is_found_in_a_log_whose_lines_carry_time_stamps(self):
        found = TIMINGS.receipts(Path(FIRST).read_text())
        self.assertEqual(len(found), 1)
        self.assertEqual(found[0]["part"], "probes-1")
        self.assertEqual(found[0]["probeSeconds"]["publication_outbox"], 190.0)

    def test_text_that_only_looks_like_a_receipt_is_skipped(self):
        text = '2026-12-03T10:00:00.0000000Z {\n2026-12-03T10:00:00.0000001Z   "version": 1,\n2026-12-03T10:00:00.0000002Z   broken\n2026-12-03T10:00:00.0000003Z }\n'
        self.assertEqual(TIMINGS.receipts(text), [])
        self.assertEqual(TIMINGS.receipts('2026-12-03T10:00:00.0000000Z {\n2026-12-03T10:00:00.0000001Z   "version": 1,\n'), [])
        self.assertEqual(TIMINGS.receipts(""), [])

    def test_the_median_of_each_probe_over_the_logs_is_the_table(self):
        document, thin = TIMINGS.build([FIRST, SECOND, FAILED, OTHER_HALF], 3, 2, "2026-12-03")
        self.assertEqual(document["probes"], {"account_session": 11.5, "admitted_history_writes": 20.0})
        self.assertEqual(thin, ["command_cancellation", "private_capture_feedback", "publication_outbox"])
        self.assertEqual((document["version"], document["jobs"], document["date"], document["basis"]), (1, 2, "2026-12-03", "CI receipts"))

    def test_a_probe_that_failed_or_was_flaky_in_a_run_does_not_count_for_that_run(self):
        document, _ = TIMINGS.build([FIRST, SECOND, FAILED], 2, 2, "2026-12-03")
        self.assertEqual(document["probes"]["publication_outbox"], 200.0)
        self.assertEqual(document["probes"]["command_cancellation"], 8.0)
        self.assertEqual(document["probes"]["account_session"], 12.0)

    def test_the_source_names_the_runs_the_logs_the_dates_and_the_half_times(self):
        document, _ = TIMINGS.build([FIRST, SECOND, FAILED, OTHER_HALF], 3, 2, "2026-12-03")
        source = document["source"]
        self.assertEqual(source["ciRuns"], [1001, 1002, 1003, 1004])
        self.assertEqual((source["ciRunsFrom"], source["ciRunsTo"]), ("2026-12-03", "2026-12-03"))
        self.assertEqual(set(source["ciStepMedianSeconds"]), {"probes-1", "probes-2"})

    def test_logs_without_probe_seconds_are_refused_with_the_reason(self):
        with tempfile.TemporaryDirectory() as temporary:
            log = Path(temporary) / "1-2.log"
            log.write_text("2026-12-03T10:00:00.0000000Z nothing here\n")
            with self.assertRaisesRegex(ValueError, "probeSeconds"):
                TIMINGS.build([str(log)], 1, 2, "2026-12-03")
        with self.assertRaisesRegex(ValueError, "appears in 9 logs"):
            TIMINGS.build([FIRST], 9, 2, "2026-12-03")

    def test_the_command_writes_the_table_that_verify_reads(self):
        with tempfile.TemporaryDirectory() as temporary:
            output = Path(temporary) / "probe-timings.json"
            with contextlib.redirect_stdout(io.StringIO()) as printed, contextlib.redirect_stderr(io.StringIO()) as complained:
                status = TIMINGS.main([FIRST, SECOND, FAILED, OTHER_HALF, "--min-runs", "2", "--output", str(output), "--date", "2026-12-03"])
            self.assertEqual(status, 0)
            self.assertIn("Wrote 4 probes from 4 runs", printed.getvalue())
            self.assertIn("private_capture_feedback", complained.getvalue())
            document = json.loads(output.read_text())
            self.assertEqual(document["probes"]["command_cancellation"], 8.0)
            self.assertEqual(output.read_text(), TIMINGS.render(document))

    def test_the_command_fails_on_a_missing_log_without_writing(self):
        with tempfile.TemporaryDirectory() as temporary:
            output = Path(temporary) / "probe-timings.json"
            with contextlib.redirect_stderr(io.StringIO()):
                self.assertEqual(TIMINGS.main([str(Path(temporary) / "none.log"), "--output", str(output)]), 2)
            self.assertFalse(output.exists())

    def test_the_checked_in_table_has_the_layout_the_command_writes(self):
        text = TIMINGS.TABLE.read_text()
        self.assertEqual(TIMINGS.render(json.loads(text)), text)

    def test_the_prediction_applies_the_quarantine_of_the_ci_runner(self):
        calls = []

        class Verify:
            @staticmethod
            def read_quarantine(ci=None):
                calls.append(ci)
                return {"ci-only"} if ci else set()

            @staticmethod
            def probe_selection(quarantine, part, table):
                names = sorted(name for name in table if name not in quarantine)
                return names[0::2] if part == "probes-1" else names[1::2]

        table = {"alpha": 10.0, "beta": 20.0, "ci-only": 30.0, "delta": 40.0}
        original = TIMINGS.load_verify
        TIMINGS.load_verify = lambda: Verify
        try:
            halves = TIMINGS.predicted_halves(table)
        finally:
            TIMINGS.load_verify = original
        self.assertEqual(calls, [True])
        self.assertEqual(halves, [(2, 50.0), (1, 20.0)])

    def test_the_predicted_half_times_are_close_under_the_checked_in_table(self):
        (first_count, first), (second_count, second) = TIMINGS.predicted_halves(json.loads(TIMINGS.TABLE.read_text())["probes"])
        self.assertGreater(first_count, 50)
        self.assertGreater(second_count, 50)
        self.assertLess(abs(first - second), 0.02 * (first + second))


if __name__ == "__main__":
    unittest.main()
