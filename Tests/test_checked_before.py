#!/usr/bin/env python3
"""scripts/dev/checked-before.py and the job of pichi-ci.yml that uses it: a merge that GitHub has already checked file
for file is not checked again, and in every doubtful case the gate runs."""
import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import subprocess
import tempfile
import types
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("checked_before", ROOT / "scripts/dev/checked-before.py")
BEFORE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(BEFORE)
GREEN = [{"name": name, "conclusion": "success"} for name in sorted(BEFORE.CHECKS)]


class CheckedBeforeTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.asked = []
        self.git("init", "-q", "-b", "main")
        self.commit("app", "one")
        self.git("checkout", "-q", "-b", "task")
        self.commit("task", "done")

    def git(self, *arguments):
        environment = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_SYSTEM": os.devnull}
        names = ("-c", "user.name=Test", "-c", "user.email=test@example.invalid", "-c", "commit.gpgsign=false")
        return subprocess.run(["git", *names, *arguments], cwd=self.root, env=environment, check=True, capture_output=True, text=True).stdout

    def commit(self, name, text):
        (self.root / name).write_text(text)
        self.git("add", name)
        self.git("commit", "-q", "-m", f"{name} {text}")

    def merge(self):
        """Merge the task branch into main as GitHub does. Returns the merged commit."""
        head = self.git("rev-parse", "task").strip()
        self.git("checkout", "-q", "main")
        self.git("merge", "-q", "--no-ff", "-m", "Merge pull request", "task")
        return head

    def decide(self, checks=GREEN, total=None, answer=None):
        def run(*command):
            if command[0] == "git":
                return self.git(*command[1:])
            self.asked.append(command)
            if isinstance(answer, Exception):
                raise answer
            return answer if answer is not None else json.dumps({"total_count": len(checks) if total is None else total, "check_runs": checks})
        printed, log = io.StringIO(), io.StringIO()
        with patch.dict(os.environ, {"GITHUB_REPOSITORY": "owner/app"}), contextlib.redirect_stdout(printed), contextlib.redirect_stderr(log):
            BEFORE.main(run)
        self.log = log.getvalue()
        return printed.getvalue()

    def test_a_merge_with_the_files_of_a_green_commit_is_not_checked_again(self):
        head = self.merge()
        self.assertEqual(self.decide([{"name": "SwiftLint on changed lines", "conclusion": "skipped"}, *GREEN]), "done=true\n")
        self.assertEqual(self.asked, [("gh", "api", f"repos/owner/app/commits/{head}/check-runs?per_page=100")])
        self.assertIn(head, self.log)

    def test_a_merge_that_brings_two_changes_together_is_checked(self):
        self.git("checkout", "-q", "main")
        self.commit("other", "merged meanwhile")
        self.merge()
        self.assertEqual(self.decide(), "done=false\n")
        self.assertEqual(self.asked, [], "no checked commit has these files")

    def test_a_commit_pushed_to_main_is_checked(self):
        self.git("checkout", "-q", "main")
        self.commit("app", "two")
        self.assertEqual(self.decide(), "done=false\n")
        self.assertEqual(self.asked, [])

    def test_the_former_tip_of_main_does_not_count_as_the_merged_commit(self):
        self.git("checkout", "-q", "main")
        self.git("merge", "-q", "--no-ff", "-s", "ours", "-m", "Keep main", "task")
        self.assertEqual(self.decide(), "done=false\n")

    def test_every_part_must_be_green(self):
        self.merge()
        for name, checks, total in (("a part is missing", GREEN[1:], None), ("a part failed", [{**GREEN[0], "conclusion": "failure"}, *GREEN[1:]], None),
                                    ("a part still runs", [{**GREEN[0], "conclusion": None}, *GREEN[1:]], None),
                                    ("a part was skipped", [{**GREEN[0], "conclusion": "skipped"}, *GREEN[1:]], None),
                                    ("a part was neutral", [{**GREEN[0], "conclusion": "neutral"}, *GREEN[1:]], None),
                                    ("a part was green once and red once", [*GREEN, {**GREEN[2], "conclusion": "failure"}], None),
                                    ("the list goes on", GREEN, 101), ("nothing was checked", [], None)):
            with self.subTest(name):
                self.assertEqual(self.decide(checks, total), "done=false\n")

    def test_the_gate_runs_when_github_does_not_answer_as_expected(self):
        self.merge()
        for answer in (subprocess.CalledProcessError(1, ["gh"]), FileNotFoundError("gh"), "", "[]", "{}", '{"total_count": 1, "check_runs": [{}]}'):
            with self.subTest(repr(answer)):
                self.assertEqual(self.decide(answer=answer), "done=false\n")
                self.assertIn("Cannot tell", self.log)


class WorkflowTests(unittest.TestCase):
    """The standard library reads no YAML, so the lines of .github/workflows/pichi-ci.yml are read as text."""

    @classmethod
    def setUpClass(cls):
        text = (ROOT / ".github/workflows/pichi-ci.yml").read_text()
        cls.checked = text.split("\n  checked:\n", 1)[1].split("\n  macos:\n", 1)[0]
        cls.macos = text.split("\n  macos:\n", 1)[1].split("\n  ios:\n", 1)[0]

    def holds(self, expression, event, ref="refs/heads/main", done="", enabled="true", run_macos=False, cancelled=False):
        outputs = types.SimpleNamespace(outputs=types.SimpleNamespace(done=done))
        names = {"github": types.SimpleNamespace(event_name=event, ref=ref), "vars": types.SimpleNamespace(PICHI_VOICE_MACOS_CI=enabled),
                 "inputs": types.SimpleNamespace(run_macos=run_macos), "needs": types.SimpleNamespace(checked=outputs), "cancelled": lambda: cancelled}
        translated = expression.replace("!cancelled()", "not cancelled()").replace("&&", " and ").replace("||", " or ")
        return bool(eval(" ".join(translated.split()), {"__builtins__": {}}, names))  # noqa: S307 - the repository's own workflow lines

    def test_the_names_are_those_of_the_gate(self):
        name = self.macos.split("    name: ", 1)[1].split("\n", 1)[0]
        parts = self.macos.split("        part: [", 1)[1].split("]", 1)[0].split(", ")
        self.assertEqual({name.replace("${{ matrix.part }}", part) for part in parts}, BEFORE.CHECKS)

    def test_only_a_push_to_main_looks_for_an_earlier_check(self):
        expression = self.checked.split("    if: ", 1)[1].split("\n", 1)[0]
        self.assertTrue(self.holds(expression, "push"))
        for event, ref in (("push", "refs/heads/codex/x"), ("pull_request", "refs/pull/1/merge"), ("merge_group", "refs/heads/q"), ("workflow_dispatch", "refs/heads/main")):
            self.assertFalse(self.holds(expression, event, ref), (event, ref))
        self.assertIn("done: ${{ steps.look.outputs.done }}", self.checked)
        self.assertIn("      - id: look\n", self.checked)
        self.assertIn("          fetch-depth: 2\n", self.checked, "a shallower checkout does not know the merged commit")
        self.assertIn('run: python3 -S scripts/dev/checked-before.py >> "$GITHUB_OUTPUT"', self.checked)
        self.assertIn("      checks: read\n", self.checked)

    def test_the_gate_is_left_out_only_after_a_finished_check_of_the_same_files(self):
        self.assertIn("    needs: checked\n", self.macos)
        expression = self.macos.split("    if: >-\n", 1)[1].split("    runs-on: ", 1)[0]
        self.assertFalse(self.holds(expression, "push", done="true"))
        for done in ("false", ""):  # the job that looks was green, was skipped or failed
            self.assertTrue(self.holds(expression, "push", done=done), done)
        self.assertTrue(self.holds(expression, "pull_request", "refs/pull/1/merge"))
        self.assertTrue(self.holds(expression, "merge_group", "refs/heads/q"))
        self.assertTrue(self.holds(expression, "workflow_dispatch", run_macos=True, enabled=""))
        self.assertFalse(self.holds(expression, "workflow_dispatch"))
        self.assertFalse(self.holds(expression, "push", "refs/heads/codex/x"))
        self.assertFalse(self.holds(expression, "pull_request", "refs/pull/1/merge", enabled=""))
        self.assertFalse(self.holds(expression, "pull_request", "refs/pull/1/merge", cancelled=True))


if __name__ == "__main__":
    unittest.main()
