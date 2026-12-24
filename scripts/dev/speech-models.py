#!/usr/bin/env python3
"""Fetch the speech models that the real-model tests of the gate wait for.

Those tests need Parakeet TDT v2 and Silero VAD in the home of their run. The app downloads both from Hugging Face, so
an hour in which that host was slow failed the gate of four pull requests at once (2026-12-23). GitHub's cache keeps the
files instead: the job "models" of .github/workflows/pichi-ci.yml fills it with this script, and scripts/dev/verify hands
the folder to its step xctest-models. Without the folder the tests download the models as before.

Usage: speech-models.py FOLDER

FOLDER gets every file under the path it has in a home folder, and it appears only when all of them are there and
whole. The revisions are fixed here: a newer model is a change of this file, which also names the cache entry.
"""
import argparse
import hashlib
import http.client
import json
from pathlib import Path
import shutil
import sys
import time
import urllib.parse
import urllib.request

HOST = "https://huggingface.co"
# Repository, revision, the folder of the home where the app looks for it, and the files that it loads.
MODELS = (
    ("FluidInference/parakeet-tdt-0.6b-v2-coreml", "ee09c569f73759e6d44c9bd16766f477b2b36d39",
     "Library/Application Support/ai.pichi.voice.regression.debug/Models",
     ("Preprocessor.mlmodelc/", "Encoder.mlmodelc/", "Decoder.mlmodelc/", "JointDecision.mlmodelc/", "config.json", "parakeet_vocab.json")),
    ("FluidInference/silero-vad-coreml", "b419383c55c110e2c9271fa6ee0ea83d03c70d96",
     "Library/Application Support/FluidAudio/Models",
     ("silero-vad-unified-256ms-v6.0.0.mlmodelc/", "config.json")),
)
PAUSES = (5, 15, 45, 135)
SILENCE_SECONDS = 60


def patiently(what, action, pause=time.sleep):
    """The result of the action. A failure of the host is tried again after each pause, and the last one is raised."""
    for seconds in PAUSES:
        try:
            return action()
        except (OSError, ValueError, http.client.HTTPException) as error:
            print(f"{what}: {error!r}. Trying again in {seconds} s.", file=sys.stderr, flush=True)
            pause(seconds)
    return action()


def listing(repository, revision):
    with urllib.request.urlopen(f"{HOST}/api/models/{repository}/tree/{revision}?recursive=true", timeout=SILENCE_SECONDS) as answer:
        return {entry["path"]: entry for entry in json.load(answer) if entry["type"] == "file"}


def fetch(repository, revision, entry, target):
    """Download one file and compare it with the sum that the listing gives: SHA-256 of a large file, Git's of a small one."""
    large = entry.get("lfs")
    total = hashlib.sha256() if large else hashlib.sha1(b"blob %d\0" % entry["size"])
    address = f"{HOST}/{repository}/resolve/{revision}/{urllib.parse.quote(entry['path'])}"
    target.parent.mkdir(parents=True, exist_ok=True)
    with urllib.request.urlopen(address, timeout=SILENCE_SECONDS) as answer, target.open("wb") as file:
        while chunk := answer.read(1 << 20):
            total.update(chunk)
            file.write(chunk)
    if total.hexdigest() != (large or entry)["oid"]:
        raise ValueError(f"{entry['path']} arrived damaged")


def main(arguments=None, pause=time.sleep):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("folder", type=Path)
    folder = parser.parse_args(arguments).folder
    if folder.exists():
        print(f"{folder} is already there.")
        return
    partial = folder.with_name(f"{folder.name}.partial")
    shutil.rmtree(partial, ignore_errors=True)
    size = 0
    for repository, revision, place, names in MODELS:
        files = patiently(repository, lambda: listing(repository, revision), pause)
        for name in names:
            wanted = [entry for path, entry in files.items() if path == name or (name.endswith("/") and path.startswith(name))]
            if not wanted:
                sys.exit(f"{repository} has no {name} at {revision}.")
            for entry in wanted:
                target = partial / place / repository.split("/")[1] / entry["path"]
                patiently(entry["path"], lambda: fetch(repository, revision, entry, target), pause)
                size += entry["size"]
    partial.rename(folder)
    print(f"{folder} holds {size / 1e6:.0f} MB.")


if __name__ == "__main__":
    main()
