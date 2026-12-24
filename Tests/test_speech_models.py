#!/usr/bin/env python3
"""scripts/dev/speech-models.py and the jobs of pichi-ci.yml that keep its files: the real-model tests find whole models
in the home of their run, and without them the gate works as before."""
import contextlib
import hashlib
import importlib.util
import io
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
import urllib.error

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("speech_models", ROOT / "scripts/dev/speech-models.py")
MODELS = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODELS)
BUSY = urllib.error.HTTPError("https://huggingface.co", 504, "Gateway Time-out", None, None)


class FakeHost:
    """Answers like Hugging Face for one repository. An address with troubles gives them first, one for each request."""

    def __init__(self, files, troubles=None):
        self.files, self.troubles, self.asked = files, troubles or {}, []

    def open(self, address, timeout):
        assert timeout, "a silent host must not hold the job"
        self.asked.append(address)
        for part, answers in self.troubles.items():
            if part in address and answers:
                answer = answers.pop(0)
                if isinstance(answer, Exception):
                    raise answer
                return contextlib.nullcontext(io.BytesIO(answer))
        if "/tree/" in address:
            return contextlib.nullcontext(io.BytesIO(json.dumps([self.entry(path) for path in self.files] + [{"type": "directory", "path": "Net"}]).encode()))
        return contextlib.nullcontext(io.BytesIO(self.files[address.split("/resolve/r1/", 1)[1]]))

    def entry(self, path):
        data = self.files[path]
        entry = {"type": "file", "path": path, "size": len(data), "oid": hashlib.sha1(b"blob %d\0" % len(data) + data).hexdigest()}
        if path.endswith(".bin"):
            entry["lfs"] = {"oid": hashlib.sha256(data).hexdigest()}
        return entry


class FetchTests(unittest.TestCase):
    FILES = {"Net/weights/weight.bin": b"weights", "Net/model.mil": b"program", "config.json": b"{}", "README.md": b"text", "Other/weight.bin": b"other"}

    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.folder = Path(temporary.name) / "kept/speech-models"
        self.pauses = []

    def run_script(self, host, names=("Net/", "config.json")):
        self.log = io.StringIO()
        with patch.object(MODELS, "MODELS", (("team/net", "r1", "Library/Models", names),)), patch("urllib.request.urlopen", host.open), \
                contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(self.log):
            MODELS.main([str(self.folder)], self.pauses.append)

    def kept(self):
        return {str(path.relative_to(self.folder)): path.read_bytes() for path in self.folder.rglob("*") if path.is_file()}

    def test_the_files_that_the_app_loads_get_the_place_they_have_in_a_home(self):
        self.run_script(FakeHost(self.FILES))
        self.assertEqual(self.kept(), {"Library/Models/net/Net/weights/weight.bin": b"weights", "Library/Models/net/Net/model.mil": b"program",
                                       "Library/Models/net/config.json": b"{}"})
        self.assertEqual([path.name for path in self.folder.parent.iterdir()], ["speech-models"])
        self.assertEqual(self.pauses, [])

    def test_a_busy_host_and_a_damaged_file_are_tried_again(self):
        host = FakeHost(self.FILES, {"/tree/": [BUSY, b"<html>"], "weight.bin": [TimeoutError("silent"), b"weig"], "model.mil": [b"error page"]})
        self.run_script(host)
        self.assertEqual(self.kept()["Library/Models/net/Net/weights/weight.bin"], b"weights")
        self.assertEqual(self.kept()["Library/Models/net/Net/model.mil"], b"program")
        self.assertEqual(sorted(self.pauses), [5, 5, 5, 15, 15])
        self.assertIn("504", self.log.getvalue())

    def test_a_host_that_stays_away_leaves_no_folder(self):
        with self.assertRaises(urllib.error.HTTPError):
            self.run_script(FakeHost(self.FILES, {"weight.bin": [BUSY] * 9}))
        self.assertEqual(self.pauses, list(MODELS.PAUSES))
        self.assertFalse(self.folder.exists(), "a part of the models must not look like all of them")
        self.run_script(FakeHost(self.FILES))
        self.assertEqual(len(self.kept()), 3)

    def test_a_missing_model_is_named(self):
        with self.assertRaisesRegex(SystemExit, "team/net has no Joint/ at r1"):
            self.run_script(FakeHost(self.FILES), ("Net/", "Joint/"))
        self.assertFalse(self.folder.exists())

    def test_a_folder_that_is_there_is_left_alone(self):
        self.folder.mkdir(parents=True)
        host = FakeHost(self.FILES)
        self.run_script(host)
        self.assertEqual((host.asked, self.kept()), ([], {}))

    def test_the_places_are_those_of_the_regression_app_and_the_revisions_are_fixed(self):
        identity = (ROOT / "scripts/dev/macos.sh").read_text().split("-configuration Debug PICHI_BUNDLE_IDENTIFIER=", 1)[1].split(" ", 1)[0]
        self.assertEqual({repository.split("/")[1]: place for repository, _, place, _ in MODELS.MODELS},
                         {"parakeet-tdt-0.6b-v2-coreml": f"Library/Application Support/{identity}.debug/Models",
                          "silero-vad-coreml": "Library/Application Support/FluidAudio/Models"})
        for _, revision, _, _ in MODELS.MODELS:
            self.assertRegex(revision, "^[0-9a-f]{40}$")


class WorkflowTests(unittest.TestCase):
    """The standard library reads no YAML, so the lines of .github/workflows/pichi-ci.yml are read as text."""

    @classmethod
    def setUpClass(cls):
        text = (ROOT / ".github/workflows/pichi-ci.yml").read_text()
        cls.models = text.split("\n  models:\n", 1)[1].split("\n  checked:\n", 1)[0]
        cls.macos = text.split("\n  macos:\n", 1)[1].split("\n  ios:\n", 1)[0]

    def test_every_step_names_the_same_entry_of_the_cache(self):
        entry = "          path: .build/speech-models\n          key: speech-models-${{ hashFiles('scripts/dev/speech-models.py') }}\n"
        self.assertEqual((self.models.count(entry), self.macos.count(entry)), (2, 1))
        self.assertEqual((self.models.count("actions/cache/"), self.macos.count("actions/cache/")), (2, 1))
        self.assertIn("run: python3 -S scripts/dev/speech-models.py .build/speech-models\n", self.models)
        self.assertIn("          PICHI_SPEECH_MODELS: ${{ github.workspace }}/.build/speech-models\n", self.macos)

    def test_a_host_that_stays_away_turns_no_check_red_and_keeps_nothing(self):
        fetch = self.models.split("        id: fetch\n", 1)[1].split("      - name: ", 1)[0]
        # A step that runs out of its own time counts as failed, which the next line allows; a job that does is red.
        self.assertIn("        timeout-minutes: 15\n        continue-on-error: true\n", fetch)
        self.assertIn("    timeout-minutes: 20\n    steps:\n", self.models)
        self.assertIn("        if: steps.fetch.outcome == 'success'\n        uses: actions/cache/save@", self.models)
        restore = self.macos.split("      - name: Get the speech models for the tests\n", 1)[1].split("      - name: ", 1)[0]
        self.assertIn("        continue-on-error: true\n", restore)


if __name__ == "__main__":
    unittest.main()
