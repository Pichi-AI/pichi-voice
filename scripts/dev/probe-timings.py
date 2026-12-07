#!/usr/bin/env python3
"""Rebuild scripts/dev/probe-timings.json, the table that splits the probes into the two halves of the CI gate.

The receipt of a probes part lists probeSeconds, the seconds of every probe the run finished, and CI prints
the receipt in the job log. Download the logs of the probes jobs of recent successful runs of pichi-ci.yml,
named <run id>-<job id>.log, and pass them here; the table takes the median of every probe over the logs:

  dir=.build/probe-timings-logs
  mkdir -p "$dir"
  gh run list --repo Pichi-AI/pichi-voice --workflow pichi-ci.yml --status success --limit 12 --json databaseId --jq '.[].databaseId' |
  while read -r run; do
    gh run view "$run" --repo Pichi-AI/pichi-voice --json jobs --jq '.jobs[] | select(.name | startswith("macOS gate L1 (probes")) | .databaseId' |
    while read -r job; do gh api "repos/Pichi-AI/pichi-voice/actions/jobs/$job/logs" > "$dir/$run-$job.log"; done
  done
  python3 -S scripts/dev/probe-timings.py "$dir"/*.log

A probe that failed in a run, or failed there and passed on the alone retry, does not count for that run. A probe
seen in fewer than --min-runs logs stays out of the table and counts as the median until it has been measured.
"""

import argparse
from datetime import datetime, timezone
import importlib.machinery
import importlib.util
import json
from pathlib import Path
import re
import statistics
import sys

ROOT = Path(__file__).resolve().parents[2]
TABLE = ROOT / "scripts/dev/probe-timings.json"
STAMP = re.compile(r"^\d{4}-\d\d-\d\dT[\d:.]+Z ")
UNIT = ("estimated seconds of one probe on a CI runner (xcode-27, 3 cores) with 2 probes at once; "
        "the wall time of a half is about its sum divided by jobs")


def receipts(text):
    """The receipts a job log prints, as dictionaries. The log prefixes every line with a time stamp, and
    the receipt starts with a line `{` followed by its version and ends with the next line `}`."""
    lines = [STAMP.sub("", line.rstrip("\r")) for line in text.splitlines()]
    found, index = [], 0
    while index < len(lines):
        if lines[index] == "{" and index + 1 < len(lines) and lines[index + 1].startswith('  "version"'):
            end = next((number for number in range(index + 1, len(lines)) if lines[number] == "}"), None)
            if end is None:
                break
            try:
                found.append(json.loads("\n".join(lines[index:end + 1])))
            except ValueError:
                pass
            index = end
        index += 1
    return found


def run_id(path):
    match = re.match(r"(\d+)", Path(path).name)
    return int(match.group(1)) if match else Path(path).stem


def collect(paths):
    """Seconds per probe over every receipt of the logs with probeSeconds, plus what the logs were."""
    seconds, runs, starts, halves = {}, [], [], {}
    for path in paths:
        used = False
        for receipt in receipts(Path(path).read_text(errors="replace")):
            measured = receipt.get("probeSeconds")
            if not isinstance(measured, dict) or not measured:
                continue
            used = True
            unusable = set(receipt.get("probesFailed", [])) | set(receipt.get("probesFlaky", []))
            for name, value in measured.items():
                if name not in unusable and isinstance(value, (int, float)) and not isinstance(value, bool) and value > 0:
                    seconds.setdefault(name, []).append(float(value))
            starts.append(str(receipt.get("startedAt", "")))
            if receipt.get("part") and isinstance(receipt.get("seconds"), (int, float)):
                halves.setdefault(receipt["part"], []).append(receipt["seconds"])
        if used and run_id(path) not in runs:
            runs.append(run_id(path))
    return seconds, runs, sorted(start for start in starts if start), halves


def build(paths, min_runs, jobs, today):
    seconds, runs, starts, halves = collect(paths)
    if not seconds:
        raise ValueError("no receipt with probeSeconds in these logs: the probes parts print it since the change "
                         "that added scripts/dev/probe-timings.py, so take logs of runs after that")
    table = {name: round(statistics.median(values), 1) for name, values in sorted(seconds.items()) if len(values) >= min_runs}
    thin = sorted(name for name, values in seconds.items() if len(values) < min_runs)
    if not table:
        raise ValueError(f"no probe appears in {min_runs} logs")
    source = {"note": "Median over the probes jobs of the CI runs below, from the probeSeconds of their receipts. "
                      "Refresh with scripts/dev/probe-timings.py.",
              "ciRuns": runs, "ciRunsFrom": starts[0][:10] if starts else "", "ciRunsTo": starts[-1][:10] if starts else "",
              "ciStepMedianSeconds": {part: round(statistics.median(values), 1) for part, values in sorted(halves.items())}}
    return {"version": 1, "unit": UNIT, "jobs": jobs, "basis": "CI receipts", "date": today, "source": source, "probes": table}, thin


def render(document):
    """The layout of the checked-in file: one probe per line and short lists on one line, so a refresh reads as a diff."""
    dump = json.dumps
    lines = ["{"]
    keys = [key for key in document if key not in ("source", "probes")]
    lines += [f" {dump(key)}: {dump(document[key])}," for key in keys]
    source = document["source"]
    lines.append(' "source": {')
    lines += [f"  {dump(key)}: {dump(value)}" + ("," if number < len(source) - 1 else "") for number, (key, value) in enumerate(source.items())]
    lines.append(" },")
    lines.append(' "probes": {')
    probes = document["probes"]
    lines += [f"  {dump(name)}: {value}" + ("," if number < len(probes) - 1 else "") for number, (name, value) in enumerate(probes.items())]
    lines += [" }", "}", ""]
    return "\n".join(lines)


def load_verify():
    loader = importlib.machinery.SourceFileLoader("verify", str(ROOT / "scripts/dev/verify"))
    spec = importlib.util.spec_from_loader("verify", loader)
    verify = importlib.util.module_from_spec(spec)
    sys.dont_write_bytecode = True
    loader.exec_module(verify)
    return verify


def predicted_halves(table):
    """Predicted wall seconds of each half under this table, from the probes the CI gate selects now.

    The table describes the CI runner, so the prediction applies the quarantine as CI does, entries with
    "scope": "ci" included, also when this command runs on a developer Mac.
    """
    verify = load_verify()
    typical = statistics.median(table.values())
    quarantine = verify.read_quarantine(ci=True)
    return [(len(names), sum(table.get(name, typical) for name in names))
            for names in (verify.probe_selection(quarantine, part, table) for part in ("probes-1", "probes-2"))]


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("logs", nargs="+", metavar="LOG", help="Job logs of the probes parts, named <run id>-<job id>.log")
    parser.add_argument("--output", type=Path, default=TABLE, help="Where to write the table (default: the checked-in one)")
    parser.add_argument("--min-runs", type=int, default=3, help="Fewest logs a probe must appear in (default 3)")
    parser.add_argument("--jobs", type=int, default=2, help="Probes at once on the runner (default 2)")
    parser.add_argument("--date", default=datetime.now(timezone.utc).strftime("%Y-%m-%d"), help="Date written into the table")
    arguments = parser.parse_args(argv)
    try:
        document, thin = build(arguments.logs, arguments.min_runs, arguments.jobs, arguments.date)
    except (OSError, ValueError) as error:
        print(f"probe-timings: {error}", file=sys.stderr)
        return 2
    arguments.output.write_text(render(document))
    print(f"Wrote {len(document['probes'])} probes from {len(document['source']['ciRuns'])} runs to {arguments.output}")
    if thin:
        print(f"Measured in fewer than {arguments.min_runs} logs, so counted as the median: {', '.join(thin)}", file=sys.stderr)
    if arguments.output.resolve() == TABLE.resolve():
        for part, (count, seconds) in zip(("probes-1", "probes-2"), predicted_halves(document["probes"])):
            print(f"{part}: {count} probes, about {seconds / arguments.jobs:.0f} s")
    return 0


if __name__ == "__main__":
    sys.exit(main())
