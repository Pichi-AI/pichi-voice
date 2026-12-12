#!/usr/bin/env python3
"""Measure how many of the lines a change adds or modifies under Sources/ the XCTest run executed.

Usage (from the repository root, standard library only):
  python3 -S scripts/dev/changed-line-coverage.py --base origin/main --xcresult <tests.xcresult> --threshold 80 --output <file>
  python3 -S scripts/dev/changed-line-coverage.py --diff-file <diff> --archive-dir <folder> --threshold 80 --output <file>

The changed lines are the lines on the new side of `git diff --unified=0 <merge base of --base and HEAD> HEAD` in
Swift files under Sources/ (renames are followed, deleted files are ignored). The coverage of each changed file comes
from `xcrun xccov view --archive --json --file <absolute path> <xcresult>`, one call per changed file. A changed line
counts when xccov marks it executable, and it is covered when its executionCount is above zero. A changed file that is
not in the coverage archive (for example Sources/Mobile, which the macOS tests do not compile) is listed as not
measured and is not gated.

Merged history is not gated. The commits of the change are the commits of `git rev-list --first-parent <merge
base>..HEAD` (merge commits on that chain included, so a conflict resolution made in a merge stays gated). For every
changed file with changed lines one `git blame --porcelain <merge base>..HEAD` runs. A changed line is gated when its
blame commit is one of those commits or a boundary commit (the conservative reading). A changed line whose blame
commit is reachable only through a non-first parent was merged in from another history (an upstream sync, a branch
that was gated as its own pull request): it is not gated, and it is counted per file as merged history. A blame that
fails or runs too long makes the measurement incomplete. On a pull_request run in CI HEAD is GitHub's merge ref (the base
tip and the pull request head as its parents): the commits of the change are then HEAD and the first-parent chain of
the pull request head, which is read from the GITHUB_EVENT_PATH payload or --pr-head. A file whose changed lines are all merged history gets no
xccov call. The offline mode has no history and gates every line of the diff except those of the types listed in the
hardware-bound list under --repo-root (below).

The second form is the offline mode. --diff-file holds the diff text and --archive-dir a folder of saved xccov output
(every *.json file is an object keyed by file path whose value is the list of line objects), so tests and offline
analysis run without Xcode or git history.

Hardware-bound types are not gated. Tests/changed-line-hardware-bound.json lists capture classes of the parent project
that build their producers inline and run only against real hardware (version 1; each entry has exactly path, type,
reason and approved). The order of operations: the diff, then the merged-history split, then, only when gated lines
are left, the list. In git mode an entry applies only when the identical entry is in the list at the --base revision
itself (not the merge base) and at HEAD (git ls-tree, then git show; a missing file is an empty list and an uncommitted
edit is ignored); the offline mode reads the list under --repo-root as it is and applies its entries. The range of a
listed type is found in its file at HEAD (split on "\n" only): exactly one declaration that starts at column 0, then
lines that are blank, indented or a lone "{", up to the first line that is exactly "}", where the braces counted from
the declaration must first return to zero. Then each changed file is measured with its one xccov call: when a
gated changed executable line lies in a range, no line of the whole range may have run, and the gated changed
executable lines inside it are cut from the totals. An entry that cannot be applied (not on the base yet, removed or
edited in the change, no or several declarations, a range that is not well formed, a line of the range that ran, a list
that cannot be read) leaves its lines gated as without the list and is named with the reason; it never makes the
measurement incomplete.

The result is one JSON entry (--output, and one line on stdout): status measured, incomplete or not requested, the
base and merge base, the threshold, the executable and covered changed lines, the percent, whether the threshold is
met, the files that were not measured, the uncovered line ranges per file, the changed lines of merged history that
were not gated (mergedHistoryLines in total, mergedHistoryFiles per file), the changed executable lines of listed
types that were not gated (hardwareBoundLines in total, hardwareBoundTypes per type with its ranges and reason) and the
entries of the list that were not applied (hardwareBoundNotApplied with the reason). Without --threshold the entry only
records. With it, a percent below the threshold and every incomplete measurement (no result bundle, xccov failing or
running too long, git blame failing, an unrecognized archive format) is a failure: the exit code is 1. The exit code is 0 otherwise and 2
for arguments that cannot be used.
"""
import argparse
from datetime import date
import json
import os
from pathlib import Path
import posixpath
import re
import subprocess
import sys
import time

VERSION = 1
SOURCES = "Sources/"
# The listed uncovered ranges stay readable in a job summary: this many per file and files per entry.
RANGES_PER_FILE = 20
FILES_LISTED = 100
MERGED_FILES_PRINTED = 10
XCCOV_CALL_SECONDS = 120
BLAME_CALL_SECONDS = 120
# One budget for all git blame and xccov calls of a run, below the 900 s that verify allows the whole script.
TOTAL_SECONDS = 600
GIT_SECONDS = 60
FORMAT_ERROR = "unrecognized xccov archive format"
BLAME_HEADER = re.compile(r"^([0-9a-f]{40}) \d+ (\d+)(?: \d+)?$")
HUNK = re.compile(r"^@@ -\d+(?:,(\d+))? \+(\d+)(?:,(\d+))? @@")
REGISTRY = "Tests/changed-line-hardware-bound.json"
REGISTRY_VERSION = 1
REGISTRY_KEYS = ("path", "type", "reason", "approved")
# Attributes and modifiers that may come before the keyword of a type declaration at column 0.
DECLARATION = (r"^(?:(?:@\w+(?:\([^)]*\))?|public|private|fileprivate|internal|package|open|final|nonisolated|indirect"
               r"|distributed)\s+)*(?:class|struct|actor|enum)\s+{name}\b")


class Incomplete(Exception):
    """The measurement cannot be finished. The message says why and goes into the entry as its reason."""


def unquote(name):
    """A path from a git diff header. Git quotes names with special characters in C style."""
    if not (len(name) >= 2 and name.startswith('"') and name.endswith('"')):
        return name
    body, out, index = name[1:-1], bytearray(), 0
    escapes = {"n": 10, "t": 9, "r": 13, "a": 7, "b": 8, "f": 12, "v": 11, '"': 34, "\\": 92}
    while index < len(body):
        char = body[index]
        if char == "\\" and index + 1 < len(body):
            following = body[index + 1]
            octal = re.match(r"[0-7]{1,3}", body[index + 1:])
            if octal:
                out.append(int(octal.group(), 8) & 0xFF)
                index += 1 + len(octal.group())
                continue
            out.append(escapes.get(following, ord(following) & 0xFF))
            index += 2
            continue
        out.extend(char.encode())
        index += 1
    return out.decode("utf-8", "replace")


def new_path(header):
    """The path of a '+++ ' header line, or None for /dev/null (a deleted file)."""
    name = unquote(header.rstrip("\n").rstrip("\t"))
    if name == "/dev/null":
        return None
    return name[2:] if name.startswith("b/") else name


def is_measurable(path):
    return path.startswith(SOURCES) and path.endswith(".swift")


def parse_diff(text):
    """Map the path of every Swift file under Sources/ to the sorted lines the new side adds or modifies. The diff
    is read with its hunk sizes, so an added line that itself starts with '++ ' is not taken for a file header."""
    files = {}
    path = None
    old_left = new_left = 0
    for line in text.splitlines():
        if old_left > 0 or new_left > 0:
            if line.startswith("\\"):
                continue
            if line.startswith("-"):
                old_left -= 1
            elif line.startswith("+"):
                new_left -= 1
            else:
                old_left -= 1
                new_left -= 1
            continue
        if line.startswith("diff "):
            path = None
        elif line.startswith("+++ "):
            path = new_path(line[4:])
            if path is not None and is_measurable(path):
                files.setdefault(path, set())
        elif line.startswith("@@ "):
            match = HUNK.match(line)
            if not match:
                raise Incomplete(f"cannot read the hunk header {line[:80]!r} of the diff")
            old_left = int(match.group(1)) if match.group(1) is not None else 1
            start = int(match.group(2))
            new_left = int(match.group(3)) if match.group(3) is not None else 1
            if path is not None and path in files:
                files[path].update(range(start, start + new_left))
    return {name: sorted(lines) for name, lines in files.items() if lines}


def git(root, *arguments, timeout=GIT_SECONDS, raw=False):
    """The output of a git command as text, or as bytes with raw (no newline translation, so lines count as git counts them)."""
    try:
        done = subprocess.run(["git", "-c", "core.quotePath=false", *arguments], cwd=root, capture_output=True, text=not raw,
                              timeout=timeout, check=False)
    except subprocess.TimeoutExpired as error:
        raise Incomplete(f"git {arguments[0]} ran longer than {error.timeout:.0f} s and was stopped") from error
    except (OSError, subprocess.SubprocessError) as error:
        raise Incomplete(f"git could not run: {error}") from error
    if done.returncode != 0:
        stderr = done.stderr.decode("utf-8", "replace") if isinstance(done.stderr, bytes) else done.stderr
        detail = (stderr.strip().splitlines() or ["no message"])[0]
        raise Incomplete(f"git {arguments[0]} exited {done.returncode}: {detail[:300]}")
    return done.stdout


def git_changes(root, base):
    """(merge base, diff text) of the committed change since the merge base of the base and HEAD."""
    merge_base = git(root, "merge-base", base, "HEAD").strip()
    diff = git(root, "diff", "--unified=0", "--no-color", "--no-ext-diff", "--no-textconv", "-M",
               "--src-prefix=a/", "--dst-prefix=b/", merge_base, "HEAD")
    return merge_base, diff


class Budget:
    """The time all git blame and xccov calls of a run share."""

    def __init__(self, clock=time.monotonic, total=TOTAL_SECONDS):
        self.clock = clock
        self.deadline = clock() + total

    def remaining(self, what):
        left = self.deadline - self.clock()
        if left <= 0:
            raise Incomplete(f"the time limit of {TOTAL_SECONDS} s for the git blame and xccov calls ran out before {what}")
        return left


def event_pr_head(environ):
    """The head commit of the pull request this run belongs to (the GitHub event payload), or None outside a pull_request run."""
    if environ.get("GITHUB_EVENT_NAME") != "pull_request":
        return None
    path = environ.get("GITHUB_EVENT_PATH")
    try:
        head = json.loads(Path(path).read_text())["pull_request"]["head"]["sha"]
    except (OSError, TypeError, ValueError, KeyError) as error:
        raise Incomplete(f"this is a pull_request run but its head commit is not readable from GITHUB_EVENT_PATH ({type(error).__name__})") from error
    if not isinstance(head, str) or not re.fullmatch(r"[0-9a-f]{40}", head):
        raise Incomplete("the head commit in the pull_request event is not a commit id")
    return head


def first_parent_commits(root, merge_base, pr_head=None):
    """The commits of the change itself: git rev-list --first-parent <merge base>..HEAD, merge commits included.

    On a pull_request run the checkout is GitHub's merge ref: HEAD merges the pull request head (its second parent)
    into the base. Then the first-parent chain of HEAD is that one commit, so the commits of the change are HEAD
    plus the first-parent chain of the pull request head. The shape cannot be told from a branch that merged
    another history into the base, so it is only taken when the pull request head is named (pr_head)."""
    head = git(root, "rev-parse", "HEAD").strip()
    if pr_head and pr_head != head:
        parents = git(root, "rev-list", "--parents", "-n", "1", "HEAD").split()[1:]
        if pr_head not in parents:
            raise Incomplete(f"the pull request head {pr_head[:12]} is neither HEAD nor a parent of HEAD ({head[:12]})")
        return {head} | set(git(root, "rev-list", "--first-parent", f"{merge_base}..{pr_head}").split())
    return set(git(root, "rev-list", "--first-parent", f"{merge_base}..HEAD").split())


def blame_owners(root, merge_base, path, lines, owned, budget):
    """Split the changed lines of one file into (gated, merged history) with one git blame --porcelain.

    A line is gated when its blame commit is on the first-parent chain or is a boundary commit; any other line came
    in through a non-first parent. Blame that cannot place every changed line is an incomplete measurement."""
    command = ["blame", "--porcelain"]
    for first, last in ranges(lines):
        command += ["-L", f"{first},{last}"]
    out = git(root, *command, f"{merge_base}..HEAD", "--", path, timeout=min(BLAME_CALL_SECONDS, budget.remaining(f"git blame of {path}")))
    commit_of, boundary, current = {}, set(), None
    for text in out.splitlines():
        if text.startswith("\t"):
            continue
        header = BLAME_HEADER.match(text)
        if header:
            current = header.group(1)
            commit_of[int(header.group(2))] = current
        elif text == "boundary" and current:
            boundary.add(current)
    gated, merged = [], []
    for line in lines:
        commit = commit_of.get(line)
        if commit is None:
            raise Incomplete(f"git blame of {path} does not place line {line}")
        (gated if commit in owned or commit in boundary else merged).append(line)
    return gated, merged


def ranges(lines):
    """Consecutive line numbers as [first, last] pairs."""
    found = []
    for line in sorted(lines):
        if found and line == found[-1][1] + 1:
            found[-1][1] = line
        else:
            found.append([line, line])
    return found


def spellings(root, path):
    """The ways an archive can name a repository file: absolute, resolved and relative."""
    absolute = os.path.join(str(root), path)
    return list(dict.fromkeys([absolute, os.path.realpath(absolute), path]))


def line_table(entries, path):
    """Line number to (executable, covered) from the list of line objects xccov gives for one file."""
    if not isinstance(entries, list):
        raise Incomplete(f"{FORMAT_ERROR}: the value for {path} is not a list")
    table = {}
    for entry in entries:
        if not isinstance(entry, dict):
            raise Incomplete(f"{FORMAT_ERROR}: a line entry of {path} is not an object")
        line, executable = entry.get("line"), entry.get("isExecutable")
        if isinstance(line, bool) or not isinstance(line, int) or line < 1 or not isinstance(executable, bool):
            raise Incomplete(f"{FORMAT_ERROR}: a line entry of {path} lacks line or isExecutable ({str(entry)[:80]})")
        count = entry.get("executionCount", 0 if not executable else None)
        if isinstance(count, bool) or not isinstance(count, int) or count < 0:
            raise Incomplete(f"{FORMAT_ERROR}: executionCount of line {line} of {path} is {count!r}")
        # One line can appear more than once (several instantiations of a generic): executable if any is, covered if any ran.
        was = table.get(line, (False, False))
        table[line] = (was[0] or executable, was[1] or (executable and count > 0))
    return table


def table_from(data, root, path):
    """The line table of a file from xccov's object keyed by file path, or None when the object does not hold the file."""
    if not isinstance(data, dict):
        raise Incomplete(f"{FORMAT_ERROR}: the top level is not an object keyed by file path")
    names = spellings(root, path)
    keys = [key for key in data if key in names]
    if not keys:
        if not data:
            return None
        if len(data) > 1:
            raise Incomplete(f"{FORMAT_ERROR}: none of {len(data)} keys is {path}")
        # xccov was asked for this one file and named it in a spelling of its own.
        keys = list(data)
    merged = {}
    for key in keys:
        for line, (executable, covered) in line_table(data[key], key).items():
            was = merged.get(line, (False, False))
            merged[line] = (was[0] or executable, was[1] or covered)
    return merged or None


class XccovArchive:
    """The coverage archive of a result bundle, read through xcrun xccov: one call for each file."""

    def __init__(self, bundle, root, run=None, clock=time.monotonic, total=TOTAL_SECONDS, budget=None):
        self.bundle, self.root = str(bundle), root
        self.run = run or self.subprocess_run
        self.budget = budget or Budget(clock, total)
        self.names = None
        self.listed = False

    @staticmethod
    def subprocess_run(command, timeout):
        done = subprocess.run(command, capture_output=True, text=True, timeout=timeout, check=False)
        return done.returncode, done.stdout, done.stderr

    def call(self, arguments, what):
        remaining = self.budget.remaining(what)
        try:
            return self.run(["xcrun", "xccov", "view", "--archive", *arguments, self.bundle], min(XCCOV_CALL_SECONDS, remaining))
        except subprocess.TimeoutExpired as error:
            raise Incomplete(f"xccov ran longer than {error.timeout:.0f} s for {what} and was stopped") from error
        except (OSError, subprocess.SubprocessError) as error:
            raise Incomplete(f"xcrun xccov could not run for {what}: {error}") from error

    def listing(self):
        """The set of file names the archive holds, or None when xccov gives no usable list (one call, on first use)."""
        if not self.listed:
            self.listed = True
            code, out, _ = self.call(["--file-list"], "the list of files")
            if code == 0:
                names = {line.strip() for line in out.splitlines() if line.strip().startswith("/")}
                self.names = names or None
        return self.names

    def names_held(self):
        return self.listing()

    def has(self, path):
        names = self.listing()
        if names is None:
            return None
        return any(name in names for name in spellings(self.root, path))

    def lines(self, path):
        code, out, err = self.call(["--json", "--file", os.path.join(str(self.root), path)], path)
        if code != 0:
            detail = (err.strip().splitlines() or ["no message"])[0]
            raise Incomplete(f"xccov exited {code} for {path}: {detail[:300]}")
        if not out.strip():
            return None
        try:
            data = json.loads(out)
        except ValueError as error:
            raise Incomplete(f"{FORMAT_ERROR}: the output for {path} is not JSON ({error})") from error
        return table_from(data, self.root, path)


class FolderArchive:
    """Saved xccov output, for tests and offline analysis: every *.json file of the folder is one object keyed by path."""

    def __init__(self, folder, root):
        self.root = root
        self.data = {}
        files = sorted(Path(folder).glob("*.json"))
        if not Path(folder).is_dir():
            raise Incomplete(f"the archive folder does not exist: {folder}")
        for file in files:
            try:
                value = json.loads(file.read_text())
            except (OSError, ValueError) as error:
                raise Incomplete(f"{FORMAT_ERROR}: {file.name} cannot be read as JSON ({error})") from error
            if not isinstance(value, dict):
                raise Incomplete(f"{FORMAT_ERROR}: {file.name} is not an object keyed by file path")
            for key, entries in value.items():
                self.data.setdefault(key, [])
                if isinstance(entries, list):
                    self.data[key] += entries
                else:
                    self.data[key] = entries

    def names_held(self):
        return set(self.data) or None

    def has(self, path):
        return any(name in self.data for name in spellings(self.root, path))

    def lines(self, path):
        return table_from(self.data, self.root, path)


def prefix_mismatch(archive, root, path):
    """The reason a file the archive does not name by the repository path is probably in it under another path prefix, else None.

    "Not in the archive" passes the gate, so an archive recorded in another checkout, behind a symlink or with a case
    variant must not read as "not compiled into the tests": that would let every change pass without a measurement.
    """
    names = archive.names_held()
    if not names:
        return None
    suffix = "/" + path.casefold()
    other = next((name for name in sorted(names) if name.casefold().endswith(suffix)), None)
    if other:
        return (f"path prefix mismatch: the coverage archive names {path} as {other}, not under the repository root {root} "
                f"(or its resolved path), so its coverage cannot be matched")
    roots = tuple(dict.fromkeys(base.rstrip("/") + "/" for base in (str(root), os.path.realpath(str(root)))))
    if not any(name.startswith(roots) for name in names):
        return (f"path prefix mismatch: none of the {len(names)} files of the coverage archive is under the repository root "
                f"{root} (for example {sorted(names)[0]}), so {path} cannot be matched")
    return None


def measure(changes, archive, root, hardware=None):
    """Totals over every changed file. Returns (executable, covered, files, not measured, hardware-bound keys of the entry).

    hardware maps a path to the ranges of listed types that may apply, as (first, last, type, reason). A range is used
    when a changed executable line lies in it. Then the same line table must show no executed line in the whole range:
    the changed executable lines inside it are cut from the totals (each line once), and otherwise the entry is not
    applied, its lines stay gated and a row says why."""
    executable = covered = cut_lines = 0
    files, skipped, bound, refused = [], [], [], []
    for path in sorted(changes):
        known = archive.has(path)
        if known is False:
            mismatch = prefix_mismatch(archive, root, path)
            if mismatch:
                raise Incomplete(mismatch)
            skipped.append(path)
            continue
        table = archive.lines(path)
        if table is None:
            skipped.append(path)
            continue
        counted = [line for line in changes[path] if table.get(line, (False, False))[0]]
        cut = set()
        for first, last, name, reason in (hardware or {}).get(path, []):
            inside = [line for line in counted if first <= line <= last]
            if not inside:
                continue
            ran = [line for line in range(first, last + 1) if table.get(line, (False, False))[1]]
            if ran:
                count = f"{len(ran)} line" + ("s" if len(ran) > 1 else "")
                refused.append({"path": path, "type": name, "why": f"{count} of its range {first}-{last} ran in the XCTest step (first {ran[0]}): "
                                                                   f"the type is reachable from tests, so remove its entry from {REGISTRY}"})
                continue
            cut.update(inside)
            spans = ranges(inside)
            row = {"path": path, "type": name, "lines": len(inside), "ranges": spans[:RANGES_PER_FILE]}
            if len(spans) > RANGES_PER_FILE:
                row["rangesOmitted"] = len(spans) - RANGES_PER_FILE
            bound.append({**row, "reason": reason})
        counted = [line for line in counted if line not in cut]
        cut_lines += len(cut)
        missed = [line for line in counted if not table[line][1]]
        executable += len(counted)
        covered += len(counted) - len(missed)
        if counted:
            files.append({"path": path, "executable": len(counted), "covered": len(counted) - len(missed), "uncovered": ranges(missed)})
    return executable, covered, files, skipped, dict(hardwareBoundLines=cut_lines, hardwareBoundTypes=bound, hardwareBoundNotApplied=refused)


def below(executable, covered, threshold):
    """Whether the covered share of the executable lines is under the threshold (integers only, no rounding)."""
    return threshold is not None and executable > 0 and covered * 100 < threshold * executable


def listed(files):
    """Per-file rows for the entry, with the long lists cut and the size of the rest said."""
    rows = []
    for item in files[:FILES_LISTED]:
        shown = item["uncovered"][:RANGES_PER_FILE]
        row = {**item, "uncovered": shown}
        if len(item["uncovered"]) > len(shown):
            row["uncoveredOmitted"] = len(item["uncovered"]) - len(shown)
        rows.append(row)
    return rows, max(0, len(files) - FILES_LISTED)


def split_merged_history(root, merge_base, changes, budget, pr_head=None):
    """(gated changes, merged-history counts): the changed lines of every file split by who owns them (see blame_owners).
    A file with no gated line is left out of the gated changes, so it costs no xccov call."""
    owned = first_parent_commits(root, merge_base, pr_head)
    gated, merged = {}, {}
    for path in sorted(changes):
        mine, others = blame_owners(root, merge_base, path, changes[path], owned, budget)
        if mine:
            gated[path] = mine
        if others:
            merged[path] = len(others)
    return gated, merged


def merged_rows(merged):
    """Per-file merged-history counts for the entry, the largest first, cut at the size of the other file lists."""
    rows = [{"path": path, "lines": count} for path, count in sorted(merged.items(), key=lambda item: (-item[1], item[0]))]
    return rows[:FILES_LISTED], max(0, len(rows) - FILES_LISTED)


def strict_json(text):
    """Parse JSON and refuse duplicate keys (the pattern of scripts/dev/check-test-policy.py): the last copy must not win."""
    def unique(pairs):
        seen, duplicates = set(), set()
        for key, _ in pairs:
            (duplicates if key in seen else seen).add(key)
        if duplicates:
            raise ValueError(f"duplicate keys: {', '.join(sorted(duplicates))}")
        return dict(pairs)
    return json.loads(text, object_pairs_hook=unique)


def registry_entries(text):
    """The entries of the hardware-bound list. Anything but the exact format raises ValueError with the reason."""
    data = strict_json(text)
    if not isinstance(data, dict) or set(data) != {"version", "entries"}:
        raise ValueError("the top level must be an object with exactly the keys version and entries")
    if isinstance(data["version"], bool) or data["version"] != REGISTRY_VERSION:
        raise ValueError(f"version is {data['version']!r}, expected {REGISTRY_VERSION}")
    if not isinstance(data["entries"], list):
        raise ValueError("entries is not a list")
    seen = set()
    for index, entry in enumerate(data["entries"]):
        if not isinstance(entry, dict) or set(entry) != set(REGISTRY_KEYS):
            raise ValueError(f"entry {index} must be an object with exactly the keys {', '.join(REGISTRY_KEYS)}")
        path, name, reason, approved = (entry[key] for key in REGISTRY_KEYS)
        if not isinstance(path, str) or not is_measurable(path) or posixpath.normpath(path) != path:
            raise ValueError(f"entry {index}: path {path!r} is not a .swift file under {SOURCES}")
        if not isinstance(name, str) or not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", name):
            raise ValueError(f"entry {index}: type {name!r} is not an identifier")
        if not isinstance(reason, str) or not reason.strip():
            raise ValueError(f"entry {index}: reason is empty")
        try:
            if not isinstance(approved, str) or not re.fullmatch(r"\d{4}-\d{2}-\d{2}", approved):
                raise ValueError
            date.fromisoformat(approved)
        except ValueError:
            raise ValueError(f"entry {index}: approved {approved!r} is not a date YYYY-MM-DD") from None
        if (path, name) in seen:
            raise ValueError(f"entry {index}: {path} {name} is listed twice")
        seen.add((path, name))
    return data["entries"]


def registry_at(root, rev):
    """The list at a revision: git ls-tree says whether the file is there (absent is an empty list), git show reads it."""
    if not git(root, "ls-tree", rev, "--", REGISTRY).strip():
        return []
    return registry_entries(git(root, "show", f"{rev}:{REGISTRY}"))


def type_range(text, name):
    """(first, last) line of the column-0 type `name` in a file text, or a text saying why there is no well-formed range.

    The text is split on "\\n" only (a trailing "\\r" is dropped), so the numbers agree with git and xccov. The type
    needs exactly one declaration that starts at column 0; an extension, an indented (nested) type and a commented-out
    line never match. After it every line must be blank, indented or a lone "{" up to the first line that is exactly
    "}", which ends the range. Any other line at column 0 there means the range is not well formed. The braces of the
    range must also balance: counted one by one, they must open and first return to zero on the closing line, so an
    indented closing brace of the type cannot widen the range into an indented type after it. A brace inside a string
    or a comment still counts, so a deliberate unbalanced brace in a comment can still move the range: the rule is
    textual, not a Swift parser, and fails strictly on everything else."""
    lines = [line[:-1] if line.endswith("\r") else line for line in text.split("\n")]
    pattern = re.compile(DECLARATION.replace("{name}", re.escape(name)))
    found = [number for number, line in enumerate(lines, 1) if pattern.match(line)]
    if not found:
        return f"no declaration of {name} starts at column 0"
    if len(found) > 1:
        return f"{len(found)} declarations of {name} start at column 0 (lines {', '.join(map(str, found))})"
    first = found[0]
    for number in range(first + 1, len(lines) + 1):
        line = lines[number - 1]
        if not line or line.startswith((" ", "\t")) or line == "{":
            continue
        if line == "}":
            return balanced(lines, first, number, name)
        return f"line {number} is at column 0 inside the range of {name} from line {first} and is not a lone closing brace: the range is not well formed"
    return f"the range of {name} from line {first} has no closing brace at column 0"


def balanced(lines, first, last, name):
    """(first, last) when the braces of the lines, counted one by one, open and first close again on the last line, or the
    reason they do not."""
    depth, closed = 0, None
    for number in range(first, last + 1):
        for character in lines[number - 1]:
            if character not in "{}":
                continue
            depth += 1 if character == "{" else -1
            if depth < 0:
                return f"line {number} closes more braces than the range of {name} from line {first} opened: the range is not well formed"
            if depth == 0 and closed is None:
                closed = number
    if closed is not None and closed != last:
        return f"the braces of {name} close on line {closed} before the lone closing brace on line {last}: the range is not well formed"
    if depth != 0 or closed is None:
        return f"the braces of {name} from line {first} do not balance on its lone closing brace on line {last}: the range is not well formed"
    return first, last


def file_text(root, path, offline):
    """The text of a file at HEAD (git show), or under the root in the offline mode, read as bytes."""
    if offline:
        try:
            data = (Path(root) / path).read_bytes()
        except OSError as error:
            raise Incomplete(f"cannot read {path}: {error}") from error
    else:
        data = git(root, "show", f"HEAD:{path}", raw=True)
    return data.decode("utf-8", "replace")


def hardware_bound(root, base, changes, offline):
    """(ranges, not applied): the ranges of listed types that may apply to the gated changes, as path to a list of
    (first, last, type, reason), and a row with the reason for every listed entry of a changed file that cannot apply.

    An entry applies only when the identical entry is in the list at the base revision and at HEAD (one copy under
    the root in the offline mode). A list that cannot be read applies nothing and gives one row that names the copy.
    Nothing here makes the measurement incomplete: an entry that is not applied leaves its lines gated."""
    copies = {"the repository root": None} if offline else {f"the base {base}": base, "HEAD": "HEAD"}
    read = []
    for label, rev in copies.items():
        try:
            if rev is None:
                file = Path(root) / REGISTRY
                read.append(registry_entries(file.read_text()) if file.is_file() else [])
            else:
                read.append(registry_at(root, rev))
        except (Incomplete, OSError, ValueError, RecursionError) as error:
            return {}, [{"path": REGISTRY, "type": None, "why": f"the copy at {label} cannot be read, so no entry applies: {error}"[:500]}]
    at_base, at_head = read[0], read[-1]
    head_keys = {(entry["path"], entry["type"]) for entry in at_head}
    base_keys = {(entry["path"], entry["type"]) for entry in at_base}
    applying, rows = {}, []
    for entry in at_head:
        if entry["path"] not in changes:
            continue
        if entry in at_base:
            applying.setdefault(entry["path"], []).append(entry)
        elif (entry["path"], entry["type"]) in base_keys:
            rows.append({"path": entry["path"], "type": entry["type"],
                         "why": f"the entry differs from the one in {REGISTRY} at the base {base}; an edited entry applies only after it is merged"})
        else:
            rows.append({"path": entry["path"], "type": entry["type"],
                         "why": f"in {REGISTRY} at HEAD but not at the base {base}; a new entry applies only after the pull request that adds it is merged"})
    for entry in at_base:
        if entry["path"] in changes and (entry["path"], entry["type"]) not in head_keys:
            rows.append({"path": entry["path"], "type": entry["type"],
                         "why": f"in {REGISTRY} at the base {base} but not at HEAD (removed in this change, or the branch is behind the base)"})
    ranges_of = {}
    for path in sorted(applying):
        try:
            text = file_text(root, path, offline)
        except Incomplete as error:
            rows += [{"path": path, "type": entry["type"], "why": f"the file cannot be read at HEAD: {error}"[:500]} for entry in applying[path]]
            continue
        for entry in applying[path]:
            found = type_range(text, entry["type"])
            if isinstance(found, str):
                rows.append({"path": path, "type": entry["type"], "why": f"{found} in {path}"})
            else:
                ranges_of.setdefault(path, []).append((*found, entry["type"], entry["reason"]))
    return {path: sorted(found) for path, found in ranges_of.items()}, sorted(rows, key=lambda row: (row["path"], row["type"]))


def entry_of(base, merge_base, threshold, status, **more):
    return {"version": VERSION, "status": status, "base": base, "mergeBase": merge_base, "threshold": threshold,
            "executable": None, "covered": None, "percent": None, "passed": None if threshold is None else False,
            "changedFiles": 0, "notMeasured": [], "files": [], "filesOmitted": 0,
            "mergedHistoryLines": 0, "mergedHistoryFiles": [], "mergedHistoryFilesOmitted": 0,
            "hardwareBoundLines": 0, "hardwareBoundTypes": [], "hardwareBoundNotApplied": [], **more}


def evaluate(base, threshold, root, bundle=None, archive_dir=None, diff_file=None, run=None, clock=time.monotonic, pr_head=None):
    """The entry for a change. Never raises: whatever goes wrong becomes an incomplete entry with its reason."""
    merge_base = None
    budget = Budget(clock)
    try:
        if diff_file:
            try:
                text = Path(diff_file).read_text()
            except OSError as error:
                raise Incomplete(f"cannot read the diff {diff_file}: {error}") from error
        else:
            merge_base, text = git_changes(root, base)
        changes = parse_diff(text)
        merged = {}
        if changes and not diff_file:
            changes, merged = split_merged_history(root, merge_base, changes, budget, pr_head)
        history = dict(mergedHistoryLines=sum(merged.values()))
        history["mergedHistoryFiles"], history["mergedHistoryFilesOmitted"] = merged_rows(merged)
        if not changes:
            return entry_of(base, merge_base, threshold, "measured", executable=0, covered=0, passed=None if threshold is None else True,
                            changedFiles=0, **history)
        hardware, not_applied = hardware_bound(root, base, changes, bool(diff_file))
        if archive_dir:
            archive = FolderArchive(archive_dir, root)
        elif bundle and Path(bundle).exists():
            archive = XccovArchive(bundle, root, run=run, clock=clock, budget=budget)
        else:
            raise Incomplete(f"the test result bundle is missing: {bundle or 'none was given'}")
        executable, covered, files, skipped, bound = measure(changes, archive, root, hardware)
        bound["hardwareBoundNotApplied"] = not_applied + bound["hardwareBoundNotApplied"]
        rows, omitted = listed(files)
        percent = round(100 * covered / executable, 1) if executable else None
        return entry_of(base, merge_base, threshold, "measured", executable=executable, covered=covered, percent=percent,
                        passed=None if threshold is None else not below(executable, covered, threshold),
                        changedFiles=len(changes), notMeasured=skipped, files=rows, filesOmitted=omitted, **history, **bound)
    except Incomplete as error:
        return entry_of(base, merge_base, threshold, "incomplete", reason=str(error)[:500])
    except Exception as error:  # noqa: BLE001 - a measuring bug must read as incomplete, never as passed
        return entry_of(base, merge_base, threshold, "incomplete", reason=f"{type(error).__name__}: {error}"[:500])


def gate_failed(entry):
    """With a threshold, a measurement under it and one that could not be finished both fail."""
    if entry.get("threshold") is None:
        return False
    return entry.get("status") == "incomplete" or (entry.get("status") == "measured" and entry.get("passed") is False)


def merged_note(entry):
    """What the headline says about changed lines that came in as merged history, or an empty text."""
    lines, files = entry.get("mergedHistoryLines") or 0, len(entry.get("mergedHistoryFiles") or []) + (entry.get("mergedHistoryFilesOmitted") or 0)
    if not lines:
        return ""
    return f" ({lines} changed lines of merged history in {files} files were not gated)"


def hardware_note(entry):
    """What the headline says about changed lines of listed hardware-bound types (not gated), or an empty text."""
    lines, types = entry.get("hardwareBoundLines") or 0, entry.get("hardwareBoundTypes")
    if not lines:
        return ""
    types = len(types) if isinstance(types, list) else 0
    one = lines == 1
    return (f" ({lines} changed executable {'line' if one else 'lines'} in {types} hardware-bound {'type' if types == 1 else 'types'} "
            f"{'was' if one else 'were'} not gated and no test executes {'it' if one else 'them'})")


def describe(entry):
    """One line for a log: the totals or the reason."""
    if entry["status"] == "incomplete":
        return f"incomplete: {entry.get('reason', 'no reason recorded')}"
    return describe_measured(entry) + hardware_note(entry) + merged_note(entry)


def describe_measured(entry):
    skipped = len(entry.get("notMeasured") or [])
    if not entry["executable"] and skipped and skipped >= entry.get("changedFiles", 0):
        return (f"all {skipped} changed files were not measured (not in the coverage archive), nothing was gated"
                if skipped > 1 else "the only changed file was not measured (not in the coverage archive), nothing was gated")
    if not entry["executable"] and entry.get("hardwareBoundLines"):
        return "no changed executable lines left to gate under Sources/"
    if not entry["executable"]:
        return "no changed executable lines under Sources/"
    text = f"{entry['covered']} of {entry['executable']} changed executable lines covered ({entry['percent']}%)"
    if entry.get("threshold") is not None:
        text += f", threshold {entry['threshold']}%: " + ("met" if entry["passed"] else "not met")
    return text


def span(pair):
    return str(pair[0]) if pair[0] == pair[1] else f"{pair[0]}-{pair[1]}"


def hardware_lines(entry):
    """The log lines for the listed types that were not gated and for the entries that were not applied."""
    found = []
    for item in entry.get("hardwareBoundTypes") or []:
        more = f" and {item['rangesOmitted']} more ranges" if item.get("rangesOmitted") else ""
        count = f"{item['lines']} line" + ("s" if item["lines"] != 1 else "")
        found.append(f"hardware-bound, not gated: {item['path']} {item['type']} ({count}: {', '.join(span(pair) for pair in item['ranges'])}{more})")
    for item in entry.get("hardwareBoundNotApplied") or []:
        name = f"{item['path']} {item['type']}" if item.get("type") else item["path"]
        found.append(f"hardware-bound entry not applied, its lines are gated: {name}: {item['why']}")
    return found


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--base", default="origin/main", help="The change starts at the merge base of this ref and HEAD")
    parser.add_argument("--xcresult", help="The XCTest result bundle that was recorded with code coverage")
    parser.add_argument("--archive-dir", help="Offline: a folder of saved xccov output, instead of --xcresult")
    parser.add_argument("--diff-file", help="Offline: the diff text, instead of asking git")
    parser.add_argument("--threshold", type=float, help="Percent of the changed executable lines that must be covered")
    parser.add_argument("--pr-head", help="The pull request head commit when HEAD is GitHub's merge ref of it; default: the head "
                        "commit of the GITHUB_EVENT_PATH payload on a pull_request run")
    parser.add_argument("--output", help="Where the JSON entry is written")
    parser.add_argument("--repo-root", default=os.getcwd(), help="The repository the diff and the file paths belong to")
    arguments = parser.parse_args(argv)
    if arguments.threshold is not None and not 0 <= arguments.threshold <= 100:
        print("changed-line-coverage: --threshold is a percent between 0 and 100", file=sys.stderr)
        return 2
    if not arguments.xcresult and not arguments.archive_dir:
        print("changed-line-coverage: give --xcresult or --archive-dir", file=sys.stderr)
        return 2
    try:
        pr_head = arguments.pr_head or (None if arguments.diff_file else event_pr_head(os.environ))
    except Incomplete as error:
        entry = entry_of(arguments.base, None, arguments.threshold, "incomplete", reason=str(error)[:500])
    else:
        entry = evaluate(arguments.base, arguments.threshold, arguments.repo_root, arguments.xcresult, arguments.archive_dir,
                         arguments.diff_file, pr_head=pr_head)
    if arguments.output:
        try:
            Path(arguments.output).write_text(json.dumps(entry, indent=2) + "\n")
        except OSError as error:
            print(f"changed-line-coverage: cannot write {arguments.output}: {error}", file=sys.stderr)
            return 2
    print(f"changed-line-coverage: {describe(entry)}")
    for item in entry["files"]:
        if item["uncovered"]:
            more = f" and {item['uncoveredOmitted']} more ranges" if item.get("uncoveredOmitted") else ""
            print(f"  {item['path']}: uncovered lines {', '.join(span(pair) for pair in item['uncovered'])}{more}")
    for text in hardware_lines(entry):
        print(f"  {text}")
    shown = entry.get("mergedHistoryFiles", [])[:MERGED_FILES_PRINTED]
    for item in shown:
        print(f"  merged history, not gated: {item['path']} ({item['lines']} lines)")
    rest = len(entry.get("mergedHistoryFiles", [])) + (entry.get("mergedHistoryFilesOmitted") or 0) - len(shown)
    if rest > 0:
        print(f"  merged history, not gated: {rest} more files (all in the entry)")
    if entry["notMeasured"]:
        print(f"  not measured (not in the coverage archive): {', '.join(entry['notMeasured'])}")
    return 1 if gate_failed(entry) else 0


if __name__ == "__main__":
    sys.exit(main())
