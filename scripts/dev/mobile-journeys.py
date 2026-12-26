"""Run named synthetic XCUITest journeys on disposable iPhone and iPad simulators."""
import argparse
from datetime import datetime, timezone
import importlib.util
import os
from pathlib import Path
import re
import runpy
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
TOOLS = ROOT / "scripts/dev"
TARGET = "PichiVoiceMobileUITests"
APP = "ai.pichi.voice"
SUITES = {"core": "mobile-journeys.cells", "extended": "mobile-journeys-extended.cells"}


def journeys(path):
    """Each line owns one clean installation. Require method selectors to detect partial runs."""
    seen = set()
    for number, line in enumerate(path.read_text().splitlines(), 1):
        if not line or line.startswith("#"):
            continue
        sets, _, names = line.partition("=")
        tests = names.split(",")
        if any(not re.fullmatch(r"Mobile\w+UITests/test\w+", test) for test in tests):
            raise ValueError(f"Invalid selector at {path}:{number}")
        if seen.intersection(tests) or len(set(tests)) != len(tests):
            raise ValueError(f"Duplicate selector at {path}:{number}")
        seen.update(tests)
        yield sets.split("+") if sets else [], tests
    if not seen:
        raise ValueError(f"No tests in {path}")


def check_results(tests, results):
    expected = {f"{TARGET}/{name}()" for name in tests}
    results = results or {}
    return sorted(f"{name} {results.get(name, 'missing')}" for name in expected if results.get(name) != "Passed")


def run_group(receipt, verify, fixtures, device, family, index, sets, tests, products, run):
    name = f"{family}-{index:02d}"
    result = receipt.directory / f"{name}.xcresult"
    def sim(*args):
        return subprocess.check_output(["xcrun", "simctl", args[0], device, *args[1:]], text=True).strip()

    app = products / "Debug-iphonesimulator/PichiVoiceMobile.app"
    if index > 1:
        sim("uninstall", APP)
    sim("install", str(app))
    environment = {"TEST_RUNNER_PICHI_TEST_REVISION": receipt.value["revision"]}
    if sets:
        folder = sim("get_app_container", APP, "data")
        variables, notes = fixtures.runner_variables(fixtures.expand(sets), str(ROOT))
        if notes:
            raise ValueError(str(notes))
        args = [sys.executable, "-BS", fixtures.__file__, "--container", folder]
        for key in sets:
            args.extend(["--set", key])
        if receipt.step(name + "-stage", args)["status"] != "passed":
            return
        environment.update(pair.split("=", 1) for pair in variables)
    if any(t.startswith("MobileSettingsReviewUITests/") for t in tests):
        environment["TEST_RUNNER_PICHI_SETTINGS_VISUAL_REVIEW"] = "1"
    if any(t.startswith("MobileSetupUITests/") for t in tests):
        environment["TEST_RUNNER_PICHI_SETUP_UI_ACCEPTANCE"] = "1"
    row = receipt.step(name, ["xcodebuild", "test-without-building", "-xctestrun", str(run),
                              "-destination", f"platform=iOS Simulator,id={device}", "-parallel-testing-enabled", "NO",
                              "-derivedDataPath", str(receipt.directory / "DerivedData"), "-resultBundlePath", str(result),
                              *[f"-only-testing:{TARGET}/{test}" for test in tests]], environment)
    row["tests"] = tests
    problems = check_results(tests, verify["report_results"](row, result))
    if problems:
        row.update(status="failed", note=", ".join(problems))
        print(row["note"], flush=True)
    receipt.save()


def execute(receipt, verify, fixtures, families, groups):
    products = ROOT / ".build/mobile/DerivedData/Build/Products"
    run = None
    for family in families:
        device = verify["disposable_simulator"](f"journeys-{receipt.directory.name}-{family}", family)
        record = {"family": family, "udid": device, "deleted": False}
        receipt.value["simulators"].append(record)
        try:
            receipt.save()
            if run is None:
                start = receipt.directory / "build-start"
                start.touch()
                row = receipt.step("build", ["bash", "scripts/dev/mobile.sh", "build-for-testing"],
                                   {"PICHI_MOBILE_DESTINATION": f"platform=iOS Simulator,id={device}"})
                if row["status"] != "passed":
                    return
                candidates = [p for p in products.glob("PichiVoiceMobile_*.xctestrun") if p.stat().st_mtime_ns >= start.stat().st_mtime_ns]
                if len(candidates) != 1:
                    raise RuntimeError("Expected one fresh mobile test run")
                run = candidates[0]
            if receipt.step(f"boot-{family}", ["xcrun", "simctl", "bootstatus", device, "-b"])["status"] != "passed":
                continue
            for index, (sets, tests) in enumerate(groups, 1):
                run_group(receipt, verify, fixtures, device, family, index, sets, tests, products, run)
        finally:
            subprocess.run(["xcrun", "simctl", "shutdown", device], check=False)
            record["deleted"] = subprocess.run(["xcrun", "simctl", "delete", device]).returncode == 0
            if not record["deleted"]:
                receipt.fail(f"cleanup-{family}", f"Could not remove owned simulator {device}")
            receipt.save()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--suite", choices=SUITES, default="core")
    parser.add_argument("--device", choices=["iPhone", "iPad"])
    parser.add_argument("--list", action="store_true")
    parser.add_argument("--only", help="One exact Suite/testMethod from --list")
    args = parser.parse_args()
    groups = list(journeys(ROOT / "Tests/Fixtures" / SUITES[args.suite]))
    if args.only:
        groups = [(sets, [args.only]) for sets, tests in groups if args.only in tests]
        if not groups:
            parser.error("No such test in this suite")
    if args.list:
        for _, tests in groups:
            print(*tests, sep="\n")
        return 0
    verify = runpy.run_path(str(TOOLS / "verify"))
    verify["hermetic_environment"]()
    spec = importlib.util.spec_from_file_location("fixtures", TOOLS / "stage-mobile-ui-fixtures.py")
    fixtures = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(fixtures)
    for sets, _ in groups:
        fixtures.expand(sets)
    families = [args.device] if args.device else ["iPhone", "iPad"]
    directory = ROOT / ".build/journeys" / (datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ") + f"-{os.getpid()}")
    directory.mkdir(parents=True)
    tree, dirty = verify["tree_fingerprint"](), verify["dirty_state"]()
    receipt = verify["Receipt"](directory, revision=verify["git"]("rev-parse", "HEAD").strip(), suite=args.suite,
                                simulators=[], tree=tree, workingTree="dirty" if dirty else "clean")
    print(directory, flush=True)
    def work():
        execute(receipt, verify, fixtures, families, groups)
        verify["finish"](receipt, None, tree, dirty)
    verify["run_guarded"](receipt, work)
    print(receipt.value.get("error", receipt.value["result"]))
    return 0 if receipt.value["result"] == "passed" else 1


if __name__ == "__main__":
    sys.exit(main())
