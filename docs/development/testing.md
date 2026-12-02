# Testing policy and repository map

This is the canonical test guide for [AGENTS.md](../../AGENTS.md). It defines what accompanies a change and where it belongs. Commands are mechanisms, not a requirement to run every suite.

## Behavior and coverage

Every new or changed executable behavior includes unit tests in the same change. Use the existing owning suite, including for development scripts and native adapters. A bug fix includes a regression exercising the failure. A refactor retains and, where necessary, adapts behavioral coverage. Reuse an existing test when it already exercises the complete changed contract; explain that mapping in review.

For interface interactions, add both unit tests for underlying state/actions and integration tests for the UI-to-service boundary. Exercise the real view model, controller or service composition with deterministic external substitutes. Use XCUITest when the contract depends on native controls, focus, gestures, navigation or accessibility. A service test alone cannot establish native event routing. Visual-only code changes still need automated tests of the changed presentation behavior and native inspection; do not invent meaningless assertions for static prose or asset bytes.

The goal is observable coverage of all behavior introduced or changed, not a numeric claim about every historical line. There is no enforced coverage threshold, and a repository-wide percentage is only a measurement of the XCTest run (see [Coverage](#coverage)). Do not call the whole codebase fully covered because this policy exists. If a boundary is hard to test, expose it through the existing architecture rather than waive tests or create a second implementation. Keep unexecuted required checks visible in the handoff.

Tests should fail when the contract breaks and survive internal rearrangement that preserves behavior. Assert outcomes, errors, admission decisions and relevant cleanup. Include success, failure, cancellation, persistence or recovery cases when those contracts change. Control clocks, IDs, filesystem roots and external services through existing injection seams. Keep ordinary unit tests offline and independent of personal settings, accounts, permissions and installed models. Avoid sleeps and test-order dependencies.

## Test ownership and storage

Preserve inherited target names and layout. Do not reorganize existing tests merely for naming consistency.

| Code or artifact | Versioned location and ownership |
| --- | --- |
| macOS app unit and integration tests | `Tests/FluidDictationIntegrationTests/`, the existing `FluidDictationIntegrationTests` XCTest target. Its inherited name contains both test levels. Group new cases by feature. Put new files under `Features/<feature>/`: that folder is synchronized with the target, so a new file needs no project edit. Files outside it are listed in the project one by one. Keep a file outside it only when another target also compiles it (the portable tests that `scripts/dev/update-mobile-project.py` registers for the iOS integration target) or when upstream already has it. |
| iOS app unit and hosted integration tests | `Tests/MobileIntegrationTests/`, the existing `PichiVoiceMobileIntegrationTests` target. |
| iOS native UI automation | `Tests/MobileUITests/`, the existing `PichiVoiceMobileUITests` target. |
| Shared helpers | `Tests/Support/` where compatible with the owning target, or target-local support. Keep test doubles out of production builds. |
| Small synthetic or approved public fixtures | `Tests/Fixtures/` or the owning target's `Fixtures/`. Explain provenance and licenses where needed. Register resources with the actual test target. |
| Package and native adapter unit tests | The owning `Vendor/<Package>/Tests/` tree and existing package test target. Examples include NativeTextInference, PichiGigaAM, RussianMorphology and TranscribeCpp. |
| Portable development-tool tests | Existing `Tests/test_*.py` conventions, or tests beside their owning tool under `tools/`. Use standard-library unittest or the existing runner. |
| Existing standalone probes | Maintain `Tests/run_*` and their registry in `scripts/dev/standalone-regression.py`. They are complementary legacy checks. The registry covers every `Tests/run_*` runner and lists by hand the checks that live elsewhere. The `scripts/dev/test-*.sh` probes that load real models stay manual and unregistered. |

Add new app behavior tests to actual XCTest targets. Do not introduce new tests that extract Swift declarations by text markers, assert source layout or compile a copied implementation. Maintain existing projections when required by an affected contract, but report their narrower scope and prefer migration into actual targets when part of the task. Do not split production files solely to satisfy a probe.

The root `Package.swift` has no application `testTarget`; root `swift test` does not run the app suite. Xcode schemes and project membership determine native test compilation and discovery. Add tests using the existing target membership or project-generation mechanism and verify discovery. A file merely placed under `Tests/` is not coverage.

Generated logs, `.xcresult`, screenshots, recordings, build products and test containers belong in unique ignored worktree-local directories, normally `.build/<purpose>/<run-id>/`. Existing wrappers own their result layout. Real-model fixtures, private recordings and personal data belong in ignored local storage or an authorized artifact store, never versioned fixtures. Record useful sanitized evidence in the PR or existing handoff, with revision, command, scope, result, skips and duration. Preserve needed evidence outside a worktree before removing it.

## Selecting checks

Choose the smallest set proving changed contracts and their integration. Writing required tests is separate from running unrelated suites.

| Change | Required evidence |
| --- | --- |
| Instructions or documentation only | Diff, local links/anchors and consistency with actual commands and policy. No native build. |
| Development tooling | Focused unit/regression tests and a relevant real invocation when safe. |
| Local app behavior | Focused unit tests plus the affected integration contract in the real target. A test build also establishes compilation of that configuration. |
| UI interaction | Unit tests, UI-to-service integration tests, affected target build and native changed states. Add native UI automation when event routing is part of the contract. |
| Shared service or provider contract | Unit tests and integration tests for named affected consumers. Model quality is separate from deterministic contract tests. |
| Privacy/admission or mute behavior | Unit transition/error tests plus an actual boundary check for exclusion and permitted resume/publication. For conferencing behavior, add a short smoke test in each requested platform. |
| Signing, permissions, hardware or real inference | Relevant automated tests plus exact [native acceptance](agent-workflow.md#native-acceptance). Report environmental gaps explicitly. |

Broaden checks for a concrete uncovered failure, changed shared contract or explicit task requirement. Name the risk and resolving check. Do not automatically add benchmarks, model downloads, full hardware matrices or unrelated recovery scenarios. A stalled harness gets a bounded diagnosis; repeatedly increasing timeouts is not evidence.

## Existing commands

Run from the task worktree. These entry points are not interchangeable measures of coverage.

| Command | Scope and limits |
| --- | --- |
| `bash scripts/dev/check.sh` | Portable configuration, syntax and selected tooling checks. Does not compile the native app. |
| `bash scripts/dev/macos.sh test` | macOS XCTest through the Fluid scheme, with the inherited flaky Whisper tiny fixture excluded. Requires full Xcode. |
| `bash scripts/dev/macos.sh regression -only-testing:FluidDictationIntegrationTests/<Class>` | Builds for testing once, runs selected macOS cases and retains revision-bound results. Optionally append `/testMethod`. Every worktree tests under one identity, so builds run in parallel while test runs take turns through `~/Library/Caches/pichi-voice-regression.lock`; the next run removes a lock whose process has ended. The wait counts toward the step limit of `scripts/dev/verify`, so run one gate per machine at a time. |
| `bash scripts/dev/standalone-regression.sh --list` | Lists existing registered probes without native work. Use `--only NAME` for focused runs. UI activation remains explicitly opt-in. |
| `bash scripts/dev/mobile.sh build-for-testing` | Compiles mobile app and test targets for the simulator; does not execute tests. |
| `PICHI_MOBILE_DESTINATION='platform=iOS Simulator,id=<owned-UDID>' bash scripts/dev/mobile.sh test` | Runs the mobile scheme on an explicitly owned simulator. Reserve devices and inspect selected tests before native UI work. |
| `swift test --package-path Vendor/<Package>` | Tests that package only. Isolate build/cache outputs and inspect prerequisites first. |
| `python3 -S scripts/dev/verify --changed` | One bounded gate for an integrated candidate, a changed shared contract or an explicit request. It picks a [layer](#gate-layers) from the diff and writes a receipt. An ordinary small change does not need it. |

The [development command reference](codex.md#reproducible-macos-regression) explains report formats, options and opt-in live checks. Do not repeat passing builds after documentation changes, for reassurance or just because a merge commit changes the SHA. Reuse results only when relevant source, resources, configuration, toolchain and inputs are unchanged or equivalence is demonstrated.

## Gate layers

`scripts/dev/verify` picks the layer from the diff against `origin/main`, or takes `--layer L0`, `L1` or `L2`. It writes `.build/verify/<run>/receipt.json` with the revision, each step and its duration, and what was skipped and why.

| Layer | Runs |
| --- | --- |
| L0 | `check.sh`, SwiftLint on changed lines |
| L1 | L0, XCTest without the long soak tests and the standalone probes side by side, iOS integration tests when mobile or shared sources changed, tests of a changed `Vendor/` package, the skip registry |
| L2 | L1 with the long soak tests, iOS integration and every `Vendor/` package each time |

A path with no rule takes L1, so a new kind of file cannot skip the app. XCTest is never retried. When up to three probes fail, the gate runs each of them once more, alone, after XCTest: a probe that passes then counts as passed and is named as flaky in the receipt and summary (`probesFlaky`), and one that fails again stays red. The gate sets `PYTHONDONTWRITEBYTECODE=1` for every step, so it writes no bytecode into the tree it checks. The 53 tests that start real models (4 in `CustomDictionaryManualEntryTests`, 37 in `MeetingRecoveryTests` and 12 in `MeetingSessionCoordinatorTests`, listed in `REAL_MODEL_TESTS` of `scripts/dev/verify`) run in a step of their own, `xctest-models`, after the main XCTest suite in a second run with a fresh home, so the main suite starts with an empty home; both steps belong to the xctest part and their results reach the policy check together. XCTest stays serial because about half of its classes change shared settings and parallel workers share one preferences domain, so a parallel run fails at random. L1 and L2 stop when less than 10 GB is free. A heavy step that outlives 30 minutes is stopped and stays red; a slower machine can raise that limit with `PICHI_VERIFY_STEP_LIMIT_SECONDS`, as the macOS CI job does. A layer or step that cannot run on this machine (no Xcode, no iOS simulator runtime, too little disk), or a tree that changes during the run, ends as `incomplete` with exit code 2, never as passed. For a moved tree the receipt lists in `treeChanges` only the paths whose content changed during the run, not files that were already dirty at the start.

## CI and review

The checked-in [Pichi CI workflow](../../.github/workflows/pichi-ci.yml) runs portable checks. Its macOS job runs the [L1 gate](#gate-layers) on every pull request into `main`, every push to `main` and every merge queue run while the repository variable `PICHI_VOICE_MACOS_CI` is `true`; without the variable the four jobs are never created, so a required gate check would wait forever. The gate runs as four parts side by side on separate free runners (`verify --part xctest`, `--part probes-1`, `--part probes-2` and `--part ios`), so a run takes about as long as its slowest part instead of their sum; each part has its own receipt and all four must pass. The probes are split in two halves because that part was the slowest: each half takes every other probe of the registry sorted by name, after the quarantine and without the opt-in UI probe, so the halves are disjoint and together equal the whole set (an alternating split is simple, but a new probe shifts every later probe to the other half, and the halves are not equal: by the audit's per-probe timings they differ by about 50 percent, 302 s against 458 s for the 103 probes with a timing, and a local run with 8 jobs took 75 s against 266 s, so the second half sets the time of the probes until someone rebalances it by measured durations). `--part probes` still runs every probe, for a developer Mac, and each receipt lists the probes it selected in `probesSelected`. The alone retry and the flaky report work inside each half. The account runs up to five macOS jobs at once, so the four jobs of one pull request fit; the job names are `macOS gate L1 (<part>)`. When a repository ruleset requires the merge queue, add a pull request with `gh pr merge <number> --repo Pichi-AI/pichi-voice --merge` or Merge when ready: on the `merge_group` event the queue tests main together with the queued pull requests and merges them with merge commits once every required check passes, so nobody has to bring a pull request up to date by hand after each merge. The ruleset lets the queue build at most two entries at once, eight macOS jobs, to stay near the account's limit. The queue is currently off: main lets only the owner update it, through the owner-only ruleset and the classic push restriction, and on 2026-11-21 GitHub refused queue entries under these protections, at enqueue with "Cannot update this protected ref" while the ruleset was active and at merge with `branch_protection_failure` while only the classic restriction was active. Until the owner changes these protections, merge one pull request at a time after merging main into it and a green gate, or put several ready pull requests into one integration pull request so that one gate run covers the combined tree; GitHub then marks each included pull request as merged. When the queue is on, do not enqueue within a minute after main moves: the queue drops such entries with `invalid_merge_commit`. `SwiftLint on changed lines` runs only for the pull request itself and counts as skipped in the queue, which GitHub treats as passing; the xctest part of the gate lints the changed lines itself. The push of the merged commit to `main` runs the gate once more on the tree the queue has already tested. A part that does not pass uploads its receipts, step logs, XCTest result bundles and probe runs as the artifact `gate-evidence-<part>-<run>-<attempt>` for 7 days. Mobile simulator builds have a separate opt-in; inherited [FluidVoice CI](../../.github/workflows/build.yml) is guarded to upstream. Inspect actual job conditions and repository settings before claiming native tests ran. A green portable status is not native regression or device acceptance.

Independent review maps changed behavior to unit tests and UI interaction to integration coverage. Check target membership, discovery, meaningful assertions, privacy, immutable selection, cancellation and restoration. Treat skipped, unexecuted or all-skipped cases as limitations. Coverage collection or required CI gates need an infrastructure change and an agreed baseline; do not invent a percentage here.


Synthetic ASR fixtures that terminate their service must inject a task-owned `MeetingModelResidencyCoordinator` through the existing `ASRService` initializer. Keep joined shutdown and verify that shared ordinary admission still works afterward, as in `GigaAMPreviewFinalizationXCTests`. A successful isolated test must not leave the process-wide owner terminating for the next class. This is fixture ownership, not a reason to add a production reset or a new quarantine.

### Coverage

The XCTest part of the gate can measure how much of `Sources/` the XCTest suite executes. It is a measurement for a trend, not a gate: there is no threshold, a coverage failure never turns the tests red, and [issue #165](https://github.com/Pichi-AI/pichi-voice/issues/165) stays open for a patch-coverage gate on the changed lines.

- **What is measured.** `scripts/dev/coverage-summary.py` reads `xcrun xccov view --report --json` of the test result bundle. Only files under `Sources/` count. A function is identified by (file, line, name) and counts as executed when any entry with that line has `executionCount > 0`; line coverage is `coveredLines` of `executableLines` as xccov reports it. The scopes are all of `Sources/`, `Sources/Fluid/Account`, `Persistence`, `UI`, and each folder of `Sources/Fluid/Services`. Executed functions count per (file, line, name), not per distinct executed line as in the 2026-11-19 audit (13854 of 31854), so when a closure shares a line with its enclosing function the first CI numbers read slightly higher than the audit baseline; read the first data point as the start of the trend, not as a jump. Only the main XCTest step is summarized; the real-model step and the standalone probes are not, although the real-model step gets the same compiler switch so it reuses the build products instead of compiling a second time.
- **When CI measures it.** On every push to `main` and on request: start the workflow by hand with `run_macos` and `coverage` set to true (`gh workflow run pichi-ci.yml --repo Pichi-AI/pichi-voice --ref <branch> -f run_macos=true -f coverage=true`). Pull request and merge queue runs never measure it, so they do not get slower. The run adds code-coverage flags to both `xcodebuild` calls, which costs a slower build and test run.
- **Where the result is.** The job summary of the `macOS gate L1 (xctest)` job holds a short table, and the artifact `coverage-<run>-<attempt>` holds `coverage.json` for 90 days, so the numbers form a trend over runs. A coverage step that fails (no coverage data in the bundle, `xccov` failing, a timeout) shows a warning and a note in the job summary, and the gate result stays that of the tests.
- **Locally.** `python3 -S scripts/dev/verify --part xctest --coverage` runs the XCTest part with coverage (`PICHI_REGRESSION_COVERAGE=1` in `scripts/dev/macos.sh regression` is the underlying switch). `coverage.json`, `coverage.md` and `coverage.log` are written next to the receipt, and the receipt has a `coverage` entry with the status `measured`, `failed` with the reason, or `not requested`. `python3 -S scripts/dev/coverage-summary.py --xcresult <tests.xcresult> --output-dir <folder>` summarizes an existing bundle, and `--xccov-json <file>` a saved xccov report.
