#!/usr/bin/env python3
"""Tell the macOS gate whether GitHub has already checked exactly the files of HEAD.

A pull request must contain the tip of main before it is merged, so the merge commit has the same files as the last
commit of the pull request, where every part of the gate was green. Running the parts once more takes four of the five
macOS machines for half an hour, and the checks of other pull requests wait for them.

Prints "done=true" for $GITHUB_OUTPUT when a merged parent of HEAD has the same files and every part succeeded there.
Everything else, an error included, prints "done=false", and the gate runs. The reason goes to the log.
"""
import json
import os
import subprocess
import sys

CHECKS = {f"macOS gate L1 ({part})" for part in ("xctest", "probes-1", "probes-2", "ios")}


def output(*command):
    return subprocess.run(command, check=True, capture_output=True, text=True).stdout


def merged_with_the_same_files(run=output):
    """The merged commits, which are the parents of HEAD after the first, that have exactly the files of HEAD."""
    merged = run("git", "rev-list", "--parents", "--max-count=1", "HEAD").split()[2:]
    files = run("git", "rev-parse", "HEAD^{tree}")
    return [commit for commit in merged if run("git", "rev-parse", f"{commit}^{{tree}}") == files]


def every_part_succeeded(answer):
    """Whether GitHub's list of checks is complete, has every part and has no run of a part that is not green."""
    parts = [check for check in answer["check_runs"] if check["name"] in CHECKS]
    return (len(answer["check_runs"]) == answer["total_count"] and {check["name"] for check in parts} == CHECKS
            and all(check["conclusion"] == "success" for check in parts))


def main(run=output):
    reason = "No merged commit has these files and a green gate"
    try:
        for commit in merged_with_the_same_files(run):
            checks = f"repos/{os.environ['GITHUB_REPOSITORY']}/commits/{commit}/check-runs?per_page=100"
            if every_part_succeeded(json.loads(run("gh", "api", checks))):
                print(f"The gate was green on {commit}, which has the same files. It does not run again.", file=sys.stderr)
                print("done=true")
                return
    except (OSError, KeyError, TypeError, ValueError, subprocess.CalledProcessError) as error:
        reason = f"Cannot tell ({error!r})"
    print(f"{reason}. The gate runs.", file=sys.stderr)
    print("done=false")


if __name__ == "__main__":
    main()
