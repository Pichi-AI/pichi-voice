#!/usr/bin/env python3
"""Summarize the code coverage of an XCTest run by area of Sources/.

Usage (from the repository root, standard library only):
  python3 -S scripts/dev/coverage-summary.py --xcresult <tests.xcresult> --revision <sha> --output-dir <folder>
  python3 -S scripts/dev/coverage-summary.py --xccov-json <saved xccov report> --output-dir <folder>

The first form calls `xcrun xccov view --report --json`. The second reads a report that was saved earlier, which is
how the tests and offline analysis run without Xcode. Both write coverage.json and coverage.md to the output folder.
There is no threshold: the report only measures. The exit code is 0 when both files were written and 1 with a
message on stderr otherwise.
"""
import argparse
import collections
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import subprocess
import sys

VERSION = 1
ALL = "Sources (all)"
SERVICES = "Sources/Fluid/Services/"
LOOSE = SERVICES + "(files in the folder itself)"
FIXED_SCOPES = ("Account", "Persistence", "UI")
DEFINITION = ("Only files under Sources/ count. A function is identified by (file, line, name) and counts as executed "
              "when any entry with that line in any test target has executionCount > 0. Line coverage is "
              "coveredLines of executableLines as xccov reports it; when several targets report one file, the "
              "report with more executable lines is used.")
XCCOV_LIMIT_SECONDS = 600
# The job summary stays compact: every fixed area, then this many of the largest service folders.
MARKDOWN_SERVICE_ROWS = 15


class CoverageError(Exception):
    """The input cannot be summarized. The message says why and goes to the person reading the log."""


def load_xcresult(bundle):
    if not Path(bundle).exists():
        raise CoverageError(f"the test result bundle does not exist: {bundle}")
    try:
        done = subprocess.run(["xcrun", "xccov", "view", "--report", "--json", str(bundle)], capture_output=True, text=True,
                              timeout=XCCOV_LIMIT_SECONDS, check=False)
    except (OSError, subprocess.SubprocessError) as error:
        raise CoverageError(f"xcrun xccov could not run: {error}") from error
    if done.returncode != 0:
        detail = (done.stderr.strip().splitlines() or ["no message"])[0]
        raise CoverageError(f"xccov could not read {bundle} (exit {done.returncode}): {detail[:300]}")
    return parse(done.stdout, f"the xccov report of {bundle}")


def load_json_file(path):
    try:
        text = Path(path).read_text()
    except OSError as error:
        raise CoverageError(f"cannot read {path}: {error}") from error
    return parse(text, str(path))


def parse(text, origin):
    try:
        return json.loads(text)
    except ValueError as error:
        raise CoverageError(f"{origin} is not valid JSON: {error}") from error


def count(value, what, path):
    if isinstance(value, bool) or not isinstance(value, int) or value < 0:
        raise CoverageError(f"malformed xccov report: {what} of {path} is {value!r}, expected a non-negative integer")
    return value


def scopes_of(path):
    yield ALL
    for top in FIXED_SCOPES:
        if path.startswith(f"Sources/Fluid/{top}/"):
            yield f"Sources/Fluid/{top}"
    if path.startswith(SERVICES):
        rest = path[len(SERVICES):]
        yield SERVICES + rest.split("/")[0] if "/" in rest else LOOSE


def relative(path, prefixes):
    for prefix in prefixes:
        if path.startswith(prefix):
            return path[len(prefix):]
    return path


def percent(part, whole):
    return round(100 * part / whole, 1) if whole else None


def summarize(report, root, revision="unknown", collected=None, source=""):
    """Reduce an xccov report to the rows of coverage.json."""
    if not isinstance(report, dict) or not isinstance(report.get("targets"), list):
        raise CoverageError("malformed xccov report: no list named targets at the top level")
    root = str(root).rstrip("/")
    prefixes = tuple(dict.fromkeys(f"{item}/" for item in (root, os.path.realpath(root))))
    functions = collections.defaultdict(set)  # path -> {(line, name)}
    executed = collections.defaultdict(set)   # path -> {line}
    lines = {}                                # path -> (covered, executable)
    for target in report["targets"]:
        if not isinstance(target, dict) or not isinstance(target.get("files", []), list):
            raise CoverageError("malformed xccov report: a target has no list named files")
        for entry in target.get("files", []):
            if not isinstance(entry, dict) or not isinstance(entry.get("path"), str):
                raise CoverageError("malformed xccov report: a file entry has no path")
            path = relative(entry["path"], prefixes)
            if not path.startswith("Sources/"):
                continue
            if not isinstance(entry.get("functions", []), list):
                raise CoverageError(f"malformed xccov report: the functions of {path} are not a list")
            for function in entry.get("functions", []):
                if not isinstance(function, dict) or not isinstance(function.get("name"), str):
                    raise CoverageError(f"malformed xccov report: a function of {path} has no name")
                line = count(function.get("lineNumber"), "lineNumber", path)
                functions[path].add((line, function["name"]))
                if count(function.get("executionCount", 0), "executionCount", path) > 0:
                    executed[path].add(line)
            pair = (count(entry.get("coveredLines", 0), "coveredLines", path),
                    count(entry.get("executableLines", 0), "executableLines", path))
            if path not in lines or pair[1] > lines[path][1]:
                lines[path] = pair
    if not lines and not functions:
        raise CoverageError("the report holds no file under Sources/; was code coverage enabled for the run "
                            "(PICHI_REGRESSION_COVERAGE=1) and did the tests start?")
    totals = collections.Counter()
    runs = collections.Counter()
    covered = collections.Counter()
    executable = collections.Counter()
    for path in set(functions) | set(lines):
        for scope in scopes_of(path):
            totals[scope] += len(functions[path]) if path in functions else 0
            runs[scope] += sum(1 for line, _ in functions[path] if line in executed[path]) if path in functions else 0
            covered[scope] += lines[path][0] if path in lines else 0
            executable[scope] += lines[path][1] if path in lines else 0
    rest = sorted((scope for scope in totals if scope != ALL), key=lambda scope: (-totals[scope], scope))
    rows = [{"scope": scope, "functionsTotal": totals[scope], "functionsExecuted": runs[scope],
             "functionPercent": percent(runs[scope], totals[scope]), "linesExecutable": executable[scope],
             "linesCovered": covered[scope], "linePercent": percent(covered[scope], executable[scope])}
            for scope in [ALL, *rest]]
    return {"version": VERSION, "revision": revision,
            "collected": collected or datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
            "source": source, "definition": DEFINITION, "scopes": rows}


def cell(value, suffix=""):
    return "-" if value is None else f"{value}{suffix}"


def render_markdown(summary):
    rows = summary["scopes"]
    services = [row for row in rows if row["scope"].startswith(SERVICES)]
    shown = [row for row in rows if row not in services] + services[:MARKDOWN_SERVICE_ROWS]
    lines = ["### XCTest coverage (measurement only, no threshold)", "",
             f"Revision `{summary['revision'][:8]}`, collected {summary['collected']}.", "",
             "| Scope | Functions executed | Functions | Line coverage | Lines |",
             "|---|---:|---:|---:|---:|"]
    for row in shown:
        lines.append(f"| {row['scope']} | {row['functionsExecuted']:,} of {row['functionsTotal']:,} "
                     f"| {cell(row['functionPercent'], '%')} | {row['linesCovered']:,} of {row['linesExecutable']:,} "
                     f"| {cell(row['linePercent'], '%')} |")
    if len(services) > MARKDOWN_SERVICE_ROWS:
        lines += ["", f"{len(services) - MARKDOWN_SERVICE_ROWS} smaller service folders are in coverage.json."]
    lines += ["", f"Definition: {summary['definition']}", ""]
    return "\n".join(lines)


def write_outputs(summary, directory):
    directory = Path(directory)
    directory.mkdir(parents=True, exist_ok=True)
    (directory / "coverage.json").write_text(json.dumps(summary, indent=2, ensure_ascii=False) + "\n")
    (directory / "coverage.md").write_text(render_markdown(summary))


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--xcresult", help="A test result bundle that was recorded with code coverage")
    source.add_argument("--xccov-json", help="The output of xcrun xccov view --report --json, saved to a file")
    parser.add_argument("--output-dir", default=".", help="Where coverage.json and coverage.md are written")
    parser.add_argument("--revision", default="unknown", help="The commit under test, recorded in both files")
    parser.add_argument("--collected", help="The time to record, UTC (default: now)")
    parser.add_argument("--repo-root", default=os.getcwd(), help="File paths in the report are made relative to this folder")
    arguments = parser.parse_args(argv)
    try:
        report = load_xcresult(arguments.xcresult) if arguments.xcresult else load_json_file(arguments.xccov_json)
        origin = os.path.basename(arguments.xcresult or arguments.xccov_json)
        summary = summarize(report, arguments.repo_root, arguments.revision, arguments.collected, origin)
        write_outputs(summary, arguments.output_dir)
    except CoverageError as error:
        print(f"coverage-summary: {error}", file=sys.stderr)
        return 1
    except OSError as error:
        print(f"coverage-summary: cannot write the report: {error}", file=sys.stderr)
        return 1
    top = summary["scopes"][0]
    print(f"coverage-summary: {top['functionsExecuted']} of {top['functionsTotal']} functions executed "
          f"({cell(top['functionPercent'], '%')}), {top['linesCovered']} of {top['linesExecutable']} lines "
          f"({cell(top['linePercent'], '%')}); wrote {Path(arguments.output_dir) / 'coverage.json'}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
