#!/usr/bin/env python3
"""Summarize the code coverage of an XCTest run by area of Sources/.

Usage (from the repository root, standard library only):
  python3 -S scripts/dev/coverage-summary.py --xcresult <tests.xcresult> --revision <sha> --output-dir <folder>
  python3 -S scripts/dev/coverage-summary.py --xccov-json <saved xccov report> --output-dir <folder>
  python3 -S scripts/dev/coverage-summary.py --publish-from <verify folder> --publish-to <folder> [--summary <file>]

The first form calls `xcrun xccov view --report --json`. The second reads a report that was saved earlier, which is
how the tests and offline analysis run without Xcode. Both write coverage.json and coverage.md to the output folder.
There is no threshold: the report only measures. The exit code is 0 when both files were written and 1 with a
message on stderr otherwise.

The third form is the publishing step of CI. It takes the newest receipt.json below the verify folder (.build/verify),
reads its coverage entry (status measured, failed with a reason, or not requested), copies the coverage.json next to
the receipt into the target folder, appends the coverage.md (or a note about the failure) to the job summary file (the
--summary file, else GITHUB_STEP_SUMMARY) and prints a ::warning line for a failure. It is a measurement and never
fails the job: the exit code is 0 in every case, including no receipt and a receipt that is not valid JSON.
"""
import argparse
import collections
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import shutil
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
              "report with more executable lines is used, and with equal executable lines the one with more covered lines.")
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
            # One file can be reported by several targets. xccov gives counts, not the covered line numbers, so the
            # reports cannot be united: keep the one with more executable lines and, when they tie, the one with more
            # covered lines. Comparing the pairs makes the result independent of the order of the targets.
            if path not in lines or (pair[1], pair[0]) > (lines[path][1], lines[path][0]):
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
    lines = ["### XCTest coverage (whole-tree measurement, no threshold)", "",
             f"Revision `{summary['revision'][:8]}`, collected {summary['collected']}.", "",
             "| Scope | Functions executed | Function coverage | Lines covered | Line coverage |",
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


def newest_receipt(verify_folder):
    """The receipt.json with the latest modification time below the folder, or None."""
    def modified(path):
        try:
            return path.stat().st_mtime
        except OSError:
            return -1.0
    receipts = sorted(Path(verify_folder).glob("*/receipt.json"), key=lambda path: (modified(path), str(path)))
    return receipts[-1] if receipts else None


def append_summary(summary_path, text):
    """Add text to the job summary file. A summary that cannot be written is not worth a red job."""
    if not summary_path:
        return
    try:
        with open(summary_path, "a") as stream:
            stream.write(text)
    except OSError as error:
        print(f"Coverage: cannot write the job summary {summary_path}: {error}")


def publish_coverage(coverage, folder, target_folder, summary_path):
    """The whole-tree report of the receipt's coverage entry."""
    status = coverage.get("status")
    if status == "measured":
        try:
            shutil.copy(folder / "coverage.json", Path(target_folder) / "coverage.json")
            report = (folder / "coverage.md").read_text()
        except OSError as error:
            reason = f"the receipt says measured, but its files cannot be read: {error}"[:400]
            print(f"::warning title=Coverage report failed::{reason}")
            append_summary(summary_path, f"### XCTest coverage: failed\n\nNo coverage report this time (the test result of the gate is not affected): {reason}\n\n")
            return
        append_summary(summary_path, report + "\n")
        print("Coverage measured; the report is in the job summary and the coverage artifact.")
    elif status == "failed":
        reason = coverage.get("reason", "no reason recorded")
        print(f"::warning title=Coverage report failed::{reason}")
        append_summary(summary_path, f"### XCTest coverage: failed\n\nNo coverage report this time (the test result of the gate is not affected): {reason}\n\n")
    else:
        print(f"Coverage: {status or 'no entry'}.")


MERGED_HISTORY_LISTED = 10
HARDWARE_BOUND_LIST = "Tests/changed-line-hardware-bound.json"


def changed_lines_gate_failed(entry):
    """With a threshold, a share under it and a measurement that did not finish both fail the gate (verify's rule)."""
    if entry.get("threshold") is None:
        return False
    return entry.get("status") == "incomplete" or (entry.get("status") == "measured" and entry.get("passed") is False)


def merged_history_note(entry):
    """What the headline says about changed lines that came in as merged history (not gated), or an empty text."""
    lines = entry.get("mergedHistoryLines") or 0
    files = len(entry.get("mergedHistoryFiles") or []) + (entry.get("mergedHistoryFilesOmitted") or 0)
    return f" ({lines} changed lines of merged history in {files} files were not gated)" if lines else ""


def hardware_bound_note(entry):
    """What the headline says about changed lines of listed hardware-bound types (not gated), or an empty text."""
    lines, types = entry.get("hardwareBoundLines") or 0, entry.get("hardwareBoundTypes")
    if not lines:
        return ""
    types = len(types) if isinstance(types, list) else 0
    one = lines == 1
    return (f" ({lines} changed executable {'line' if one else 'lines'} in {types} hardware-bound {'type' if types == 1 else 'types'} "
            f"{'was' if one else 'were'} not gated and no test executes {'it' if one else 'them'})")


def changed_lines_headline(entry):
    if entry.get("status") == "incomplete":
        return f"the measurement is incomplete: {entry.get('reason', 'no reason recorded')}"
    return changed_lines_totals(entry) + hardware_bound_note(entry) + merged_history_note(entry)


def changed_lines_totals(entry):
    skipped = len(entry.get("notMeasured") or [])
    if not entry.get("executable") and skipped and skipped >= entry.get("changedFiles", 0):
        return (f"all {skipped} changed files were not measured (not in the coverage archive), nothing was gated" if skipped > 1
                else "the only changed file was not measured (not in the coverage archive), nothing was gated")
    if not entry.get("executable") and entry.get("hardwareBoundLines"):
        return "no changed executable lines left to gate under Sources/"
    if not entry.get("executable"):
        return "no changed executable lines under Sources/"
    text = f"{entry['covered']:,} of {entry['executable']:,} changed executable lines covered ({cell(entry.get('percent'), '%')})"
    if entry.get("threshold") is not None:
        text += f", threshold {entry['threshold']:g}%: " + ("met" if entry.get("passed") else "not met")
    return text


def span(pair):
    return str(pair[0]) if pair[0] == pair[1] else f"{pair[0]}-{pair[1]}"


def render_changed_lines(entry):
    """The 'Changed lines' section of the job summary."""
    gate = entry.get("threshold")
    failed = changed_lines_gate_failed(entry)
    headline = changed_lines_headline(entry)
    title = "### Changed lines" + (f" (gate: {gate:g}% of the executable changed lines)" if gate is not None else " (recorded, no threshold)")
    lines = [title, "", ("**The gate fails.** " if failed else "") + headline[0].upper() + headline[1:] + ".", ""]
    files = [item for item in entry.get("files", []) if isinstance(item, dict)]
    if files:
        lines += ["| File | Executable | Covered | Uncovered lines |", "|---|---:|---:|---|"]
        for item in files:
            ranges = ", ".join(span(pair) for pair in item.get("uncovered", []))
            if item.get("uncoveredOmitted"):
                ranges += f" and {item['uncoveredOmitted']} more ranges"
            lines.append(f"| `{item.get('path')}` | {item.get('executable')} | {item.get('covered')} | {ranges or '-'} |")
        if entry.get("filesOmitted"):
            lines.append(f"\n{entry['filesOmitted']} more files are in changed-line-coverage.json.")
        lines.append("")
    if entry.get("notMeasured"):
        lines += ["Not measured (not in the coverage archive, for example not compiled into the macOS tests), so not gated: "
                  + ", ".join(f"`{name}`" for name in entry["notMeasured"]), ""]
    merged = [item for item in entry.get("mergedHistoryFiles", []) if isinstance(item, dict)]
    if merged:
        lines += ["Merged history (changed lines that came in through a merged branch, such as an upstream sync, and were not gated): "
                  + ", ".join(f"`{item.get('path')}` ({item.get('lines')})" for item in merged[:MERGED_HISTORY_LISTED])
                  + (f" and {len(merged) - MERGED_HISTORY_LISTED + (entry.get('mergedHistoryFilesOmitted') or 0)} more files"
                     if len(merged) > MERGED_HISTORY_LISTED or entry.get("mergedHistoryFilesOmitted") else "")
                  + ". The full list is in changed-line-coverage.json.", ""]
    bound = [item for item in entry.get("hardwareBoundTypes") or [] if isinstance(item, dict)]
    if bound:
        lines += [f"Hardware-bound types (listed in `{HARDWARE_BOUND_LIST}`): their changed executable lines were not gated, "
                  "and no test executes them.", ""]
        for item in bound:
            ranges = ", ".join(span(pair) for pair in item.get("ranges") or [])
            if item.get("rangesOmitted"):
                ranges += f" and {item['rangesOmitted']} more ranges"
            count = f"{item.get('lines')} line" + ("s" if item.get("lines") != 1 else "")
            lines.append(f"- `{item.get('path')}` `{item.get('type')}`: {count} ({ranges}). {item.get('reason')}")
        lines.append("")
    refused = [item for item in entry.get("hardwareBoundNotApplied") or [] if isinstance(item, dict)]
    if refused:
        lines += [f"Entries of `{HARDWARE_BOUND_LIST}` that were not applied, so their changed lines were gated:", ""]
        for item in refused:
            name = f"`{item.get('path')}` `{item['type']}`" if item.get("type") else f"`{item.get('path')}`"
            lines.append(f"- {name}: {item.get('why')}")
        lines.append("")
    lines += [f"Base `{entry.get('base')}`, merge base `{str(entry.get('mergeBase') or 'unknown')[:8]}`.", ""]
    return "\n".join(lines)


def publish_changed_lines(entry, folder, target_folder, summary_path):
    """The changed-line result of the receipt. A gate failure is an ::error annotation here; the job turns red from verify."""
    if not isinstance(entry, dict) or entry.get("status") in (None, "not requested"):
        return
    try:
        if (folder / "changed-line-coverage.json").exists():
            shutil.copy(folder / "changed-line-coverage.json", Path(target_folder) / "changed-line-coverage.json")
    except OSError as error:
        print(f"Coverage: cannot copy changed-line-coverage.json: {error}")
    append_summary(summary_path, render_changed_lines(entry) + "\n")
    if changed_lines_gate_failed(entry):
        what = "incomplete" if entry.get("status") == "incomplete" else "below the threshold"
        print(f"::error title=Changed-line coverage {what}::{changed_lines_headline(entry)}"[:900])
    else:
        print(f"Changed lines: {changed_lines_headline(entry)}.")
    if entry.get("status") == "measured" and entry.get("hardwareBoundLines"):
        # The exemption shows on the checks page of the pull request, so a green gate is not read as full coverage.
        print(f"::notice title=Changed lines not gated (hardware-bound)::{hardware_bound_note(entry).strip()[1:-1]}. "
              f"The types are listed in {HARDWARE_BOUND_LIST}, and the job summary names them with their lines."[:900])


def publish(verify_folder, target_folder, summary_path=None):
    """Publish the coverage result of the newest verify receipt. Never raises: a measurement does not decide the job."""
    try:
        Path(target_folder).mkdir(parents=True, exist_ok=True)
    except OSError as error:
        print(f"Coverage: cannot create {target_folder}: {error}")
    receipt_path = newest_receipt(verify_folder)
    if receipt_path is None:
        print("Coverage: no receipt.")
        return
    folder = receipt_path.parent
    try:
        receipt = json.loads(receipt_path.read_text())
        coverage = receipt.get("coverage", {})
        status = coverage.get("status")
    except (OSError, ValueError, AttributeError) as error:
        reason = f"the receipt {receipt_path} cannot be read: {error}"[:400]
        print(f"::warning title=Coverage report failed::{reason}")
        append_summary(summary_path, f"### XCTest coverage: failed\n\nNo coverage report this time (the test result of the gate is not affected): {reason}\n\n")
        return
    publish_coverage(coverage, folder, target_folder, summary_path)
    publish_changed_lines(receipt.get("changedLineCoverage"), folder, target_folder, summary_path)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--xcresult", help="A test result bundle that was recorded with code coverage")
    source.add_argument("--xccov-json", help="The output of xcrun xccov view --report --json, saved to a file")
    source.add_argument("--publish-from", help="CI: the verify folder (.build/verify) whose newest receipt says how coverage went")
    parser.add_argument("--publish-to", help="With --publish-from: the folder that gets coverage.json for the artifact")
    parser.add_argument("--summary", help="With --publish-from: the job summary file to append to (default: GITHUB_STEP_SUMMARY)")
    parser.add_argument("--output-dir", default=".", help="Where coverage.json and coverage.md are written")
    parser.add_argument("--revision", default="unknown", help="The commit under test, recorded in both files")
    parser.add_argument("--collected", help="The time to record, UTC (default: now)")
    parser.add_argument("--repo-root", default=os.getcwd(), help="File paths in the report are made relative to this folder")
    arguments = parser.parse_args(argv)
    if arguments.publish_from:
        if not arguments.publish_to:
            print("::warning title=Coverage report failed::--publish-from needs --publish-to")
            return 0
        try:
            publish(arguments.publish_from, arguments.publish_to, arguments.summary or os.environ.get("GITHUB_STEP_SUMMARY"))
        except Exception as error:  # noqa: BLE001 - publishing a measurement must never fail the job
            print(f"::warning title=Coverage report failed::coverage publishing error: {type(error).__name__}: {error}"[:500])
        return 0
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
