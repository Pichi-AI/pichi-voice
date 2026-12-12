# Upstream and extension strategy

## Starting point

Pichi Voice started from FluidVoice commit `7daffb529fb9f7c8d075f686a2d3da34695a66e4`, dated October 6, 2026, in an independent development repository. Public packaging preserves the commit history and the upstream relationship maintained by Git. Product-facing instructions live in the [Pichi Voice README](../../README.md) and [user guide](../product/user-guide.md).

The repository preserves [GPL-3.0](../../LICENSE) and upstream copyright notices. A private development repository does not change the source license. Before distribution, review the obligations for the app and the separate licenses for weights, runtimes, and datasets. The public FluidVoice repository does not contain the private Fluid Intelligence runtime described in its README.

## Small downstream changes

Pichi Voice extends the upstream contracts with its product identity, mobile and local meeting workflows, additional Russian speech models and custom dictionaries. Keep the downstream changes narrow so upstream fixes remain practical to merge.

Apply the least-change principle to every change, including existing features and small fixes:

1. Inspect the corresponding FluidVoice implementation, contracts and tests before choosing an approach. Record the upstream revision and the mechanism relevant to the task.
2. Reuse the existing mechanism when it covers the capability. Preserve its control flow and extension points wherever the Pichi requirements allow.
3. Add the smallest necessary adapter or extension on top of that mechanism. Do not invent a parallel subsystem or take a fundamentally different path for the same capability.
4. Explain each necessary departure through a concrete product requirement and the existing mechanism's limitation. Review the resulting downstream delta and remove an adaptation when upstream provides an equivalent solution.

Fix shared defects within the existing mechanism with regression coverage; keeping the upstream architecture does not require retaining a known bug. Consider a generally applicable fix for upstream contribution while preserving the repository's read-only upstream boundary.

Pichi code moved out of a parent file goes to a Pichi file beside it: a file named after the moved Pichi type, or `<ParentFile>+Pichi.swift` (or `<ParentFile>+Pichi<Topic>.swift`) for Pichi members and helper types that belong to a parent file (for example `ParakeetSpeechModelCatalog+Pichi.swift`, `SettingsStore+PichiKeys.swift`). Files moved in wave 3a before this rule keep their names and places, for example `PichiMeetingCaptureExtensions.swift`, `MeetingLiveTranscriptViews.swift`, `SettingsStore+MeetingRecordingPreferences.swift` and `Mute/MeetingMicrophonePrivacyTiming.swift`, which lies in the `Mute` folder rather than beside `MeetingMicrophoneCapture.swift`. When a moved Pichi extension needs a parent `private` member, remove only the word `private` and record the line in [least-change refactoring](least-change-refactoring.md).

Tests follow the same boundary. Do not move or edit an upstream file, test or production code, only to make a test pass or to isolate it. Put new test code in Pichi files, and new macOS test files under `Tests/FluidDictationIntegrationTests/Features/<feature>/`, which needs no project edit ([testing policy](testing.md#test-ownership-and-storage)). An exception needs the owner's approval and is listed here with its reason:

| Upstream file | Test-only change | Reason | Approved |
| --- | --- | --- | --- |
| `Sources/Fluid/Services/Meeting/Backend/MeetingDiarizationModelStore.swift` | In a DEBUG build hosted by XCTest, `prepareInBackground()` returns without starting preparation; `HostedSpeakerModelPreparationTests` checks it | The FluidMeet settings sheet and the meetings view call it. In the empty test home it started the real speaker-model download, which outlived the test and held the ordinary model admission, so later tests failed with "busy" ([#191](https://github.com/Pichi-AI/pichi-voice/issues/191)). No seam in Pichi files reaches the shared store that the sheet uses. Upstream also detects the test host: `MeetingSessionStore` with the same `XCTestCase` check, `UpdateTerminationScheduler` with `XCTestConfigurationFilePath` | 2026-11-20 |
| `Tests/FluidDictationIntegrationTests/MeetingAudioComparisonProbeTests.swift` | `testFullComparisonCompletesRequestOnlyAfterReportIsSaved` offers each stage 30 s of audio as 60 buffers of 24_000 frames with advancing presentation times and a 100 ms pause per round, instead of one buffer of 1_440_000 frames. The check that `comparison.json` exists before the request completes is unchanged | Since Pichi #157 `MeetingAudioChunkWriter` admits PCM through `MeetingPCMIntakeGate` (at most 65_536 frames per buffer and 10 s queued), so the single 30 s buffer was dropped, `droppedSampleCount` stayed above zero and `hasUsefulComparison` stayed false. Real capture delivers buffers of 10-20 ms, so the input was stale and the product is correct. The probe keeps its writers private and offers no drain point, so the pause keeps the backlog at 5x realtime at most, which tolerates a stall of one writer for about 2 s before the 10 s bound would drop a buffer ([#166](https://github.com/Pichi-AI/pichi-voice/issues/166)) | 2026-11-29 (decision delegated by the owner) |
| `Tests/PrivateAIIdleUnloaderTests.swift` | In the block "activity keeps restarting the countdown" the countdown is 500 ms instead of 150 ms, activity runs 13 times at 60 ms intervals (780 ms, more than 1.5 times the countdown) instead of 4 times, and the wait for the single unload is 1200 ms instead of 400 ms | On the three-core CI virtual machine a 60 ms pause could outlast the 150 ms countdown, so the unload fired during activity. A longer countdown alone would make the check vacuous, so the activity span stays longer than the countdown; without the cancellation of the previous countdown in `PrivateAIIdleUnloader` the check fails ([#180](https://github.com/Pichi-AI/pichi-voice/issues/180)) | 2026-11-29 (decision delegated by the owner) |
| `Tests/FluidDictationIntegrationTests/MeetingRecoveryTests.swift` | `testRetryByIDRefusedWhileCorrectionIsParked` counts `store.save.start` events after `ensureRestored()` and before the correction task starts, waits up to about 2 s for the count to grow and asserts that it grew. The test body was identical to upstream | `ensureRestored()` had already put `store.save.start` into the shared `EventRecorder` before the gate closed, so the wait could end before the correction parked on the closed gate, and the retry then failed with `noRecoverableAudio` instead of `maintenanceInProgress` (1 failure in 66 CI runs, [#210](https://github.com/Pichi-AI/pichi-voice/issues/210)). No seam in Pichi files reaches this test | 2026-11-29 (decision delegated by the owner) |
| `Tests/CommandCancellationTests.swift` | `waitFor` keeps yielding between checks but stops after 5 s of wall time instead of after 10_000 yields. The helper was identical to upstream | A count of yields is no time bound: next to XCTest on the three-core CI runner 10_000 yields could pass before the fake dependency ran, so the probe `command_cancellation` failed with "Timed out awaiting fake dependency" and passed on the gate's alone retry, in 7 of 31 runs of its half from 2026-11-21 to 2026-12-01 ([#180](https://github.com/Pichi-AI/pichi-voice/issues/180#issuecomment-6875621782)) | 2026-11-29 (decision delegated by the owner) |
| `Tests/FluidDictationIntegrationTests/TerminalServiceTests.swift` | `testBackgroundedChildDoesNotHoldResult` gives the command a 1 s timeout instead of 10 s; the 5 s bound and the expected output `done` are unchanged. The rest of the file is identical to upstream | Pichi keeps its `TerminalCommandExecution` (see the partial port of 87fbef8ba): it drains the pipes until EOF and ends the whole process group at the timeout, so a backgrounded child holds the result until then instead of being left running. With 10 s the test timed out against that contract; with 1 s it checks that the result and its output still arrive promptly | Pending: owner review of the upstream sync to 39b49777b |
| `Tests/FluidDictationIntegrationTests/MeetingRecoveryTests.swift` | `testNotesTypedDuringAFailedStartSurviveOnTheRecoverableOffer` (parent #1432) expects the failed recording-state save to fail the start. Pichi's version expects the start to succeed, then checks that the notes typed while preparing reach the active session and that the notes typed later are in the completed and reloaded session | Pichi keeps capturing when a metadata save after `capture.start` fails and reports the delay instead ([Recording reliability](recording-reliability.md)), so the parent's failed-start offer never appears. The notes still survive, which is what the parent's test protects | Pending: owner review of the upstream sync to 39b49777b |
| `Tests/FluidDictationIntegrationTests/ModelImageSupportTests.swift` | `testStore_keepsEndpointsSeparate` (parent #1409) reads the recorded model back as `llava` instead of `LLAVA` and adds a check that `LLAVA` is unknown | Pichi's `ModelTemperatureSupport.key` keeps model IDs case-sensitive and normalizes only scheme, host and trailing slashes, and image support uses the same key. `ModelTemperatureSupportTests` was adapted the same way when Pichi made the key case-sensitive (Pichi PR #17, f4e9e9c0d) | Pending: owner review of the upstream sync to 39b49777b |
| `Tests/FluidDictationIntegrationTests/AnalyticsDatabaseTests.swift` | `testActivityUsageModelsAndLatencyShareOneDailySummary` (parent #1459) expects no `$set` person properties, `$process_person_profile` false, `$geoip_disable` true and an empty `$ip`, and expects the AI model `openai/custom_model` instead of `openai/gpt-x` | Pichi sends anonymous events only and replaces unreviewed model names with a generic category before storage. The earlier daily usage test carried the same anonymous-event checks | Pending: owner review of the upstream sync to 39b49777b |
| `Tests/FluidDictationIntegrationTests/FluidServeTests.swift` | The parent's #1437 and #1490 tests run against Pichi's isolated fixture app (own bundle identity, copied helper, own preference suite) instead of the real app domain; `runProcess` returns the exit code instead of throwing, so the parent's exit status 2 checks still run; the alias check confirms the bundled `fv-serve` points at `pichivoice` and recreates it beside the fixture copy; the tool is named `pichivoice`. Pichi's skill document, marker and instruction signatures predate this sync | A test host must not read or change the real app's preferences or private profile. The CLI is named `pichivoice` by the owner's decision; `fv-serve` stays as an alias | Pending: owner review of the upstream sync to 39b49777b |
| `Tests/FileTranscriptRenameTests.swift` | `testSpeakerNaming` (parent #1425) creates its store with `InMemoryFileHistoryDefaults()` instead of the file's `UserDefaults()` stub. The checks are unchanged | Pichi's standalone harness replaced the parent's `UserDefaults` stub with an in-memory `UserDefaults` subclass before this sync, because the real history store it compiles takes a `UserDefaults`. The parent's new test is otherwise as written | Pending: owner review of the upstream sync to 39b49777b |
| `Tests/FluidDictationIntegrationTests/CustomDictionaryManualEntryTests.swift` | `testExactCaseOverrideDoesNotDisableBuiltInCorrectionsForOtherCases` (parent 0ef907f33) uses the brand-derived product spelling (`AppBrand.appName` lowercased, uppercased and as is) instead of `fluid voice`, `FLUID VOICE` and `FluidVoice`. The PostHog block is unchanged | Pichi's built-in dictionary takes the product spelling from `AppBrand` (a04a7ac5e), so `fluid voice` has no built-in correction and the parent's expectation cannot hold. `DictationE2ETests` was adapted the same way in a04a7ac5e. The test still checks that an exact-case user rule leaves the built-in correction of other cases in place | Pending: owner review of the upstream sync to 39b49777b |
| `Tests/FluidDictationIntegrationTests/OverlayCaptionPresentationTests.swift` | `testWindowAndControlsStayStillThroughWrappingAndCorrections` (Pichi 2f1ac1b6d, before this sync) and `testAutoSendIndicatorFitsEveryBottomOverlayWithoutResizing` (parent #1375) configure their own `MenuBarManager` for the host ASR before they wait for its initial state. The rest of both tests is unchanged | In production `ContentView` makes this binding during startup. In Pichi `ContentView` mounts only after account restoration (`PrivateProfileRoot`), which the app-hosted test host does not complete, so the readiness flag is never set and the wait fails after 10 s | Pending: owner review of the upstream sync to 39b49777b |
| `Tests/CommandCancellationTests.swift` | `main()` calls Pichi checks kept in companion files: `confirmationClassifierAsksUnlessProvablyReadOnly` and `nonListedCommandWaitsForConfirmationThroughVoiceOwner` (`CommandCancellationTests+PichiConfirmation.swift`, 56a14c7d3, before this sync), and `imageRejectionIsRetriedOnceWithoutTheImage` and `hiddenImageRejectionWithoutAnImageIsNotRetried` (`CommandCancellationTests+PichiImageRetry.swift`). No parent check changes | The probe's `@main` runner is its only entry point, and the Pichi checks need the probe's doubles, so a separate probe would copy them. The calls run after the parent's checks | Pending: owner review of the upstream sync to 39b49777b |

```mermaid
flowchart LR
    U[FluidVoice main] --> S[Upstream sync branch]
    S --> V[Review and macOS verification]
    V --> M[Pichi Voice main]
    M --> W[Separate worktree for each task]
    W --> B[Brand resources and configuration]
    W --> P[Additional model providers]
    W --> D[Dictionary adapters]
    B --> R[Reviewed PR]
    P --> R
    D --> R
    R --> M
```

| Change | Preferred boundary |
| --- | --- |
| Branding | One identity/configuration layer and separate image/string resources; retain upstream internal names |
| Additional model using an existing backend | A model descriptor and small registry wiring |
| New inference backend | Separate provider conforming to `TranscriptionProvider`, with a narrow factory registration |
| Personal dictionaries | Separate import/schema adapter and local profiles; reuse compatible upstream vocabulary hooks |
| Optional feature | Small opt-in extension to the existing upstream mechanism; a separate adapter only for a capability upstream lacks |

The current [TranscriptionProvider](../../Sources/Fluid/Services/TranscriptionProvider.swift) already abstracts transcription, streaming, final results, and dictionary-training behavior. [ParakeetSpeechModelCatalog](../../Sources/Fluid/Services/ParakeetSpeechModelCatalog.swift), [ExternalCoreMLModelRegistry](../../Sources/Fluid/Services/ExternalCoreMLModelRegistry.swift), [ParakeetVocabularyStore](../../Sources/Fluid/Services/ParakeetVocabularyStore.swift), and [DictionaryTransferService](../../Sources/Fluid/Services/DictionaryTransferService.swift) provide existing integration boundaries. Compatibility with a specific custom model or dictionary still needs to be tested.

Avoid global text replacement of FluidVoice names, wholesale directory renames, mass formatting, and a second copy of the audio pipeline. Start by extending the existing contracts. Extract a separate portable core only if a concrete feature needs it; a large early refactor would increase upstream merge conflicts.

The current implementation keeps actual engine construction in the existing provider selection boundary. GigaAM needs an inference adapter because its Core ML, GGUF and ONNX exports, frontend and tokenizer differ from the supplied engines; it does not need a separate dictation, file, API or meeting audio pipeline. Common consumers use `TranscriptionProvider`. Optional end-of-utterance metadata belongs to `ASRTranscriptionResult`, while provider resource retirement uses the shared `releaseResidency` capability.

Meeting backends register through the existing `MeetingTranscriptionBackendRegistry`. A provider-backed adapter reuses the upstream materialization, speaker evidence and result assembly. The pipeline has one request-bound runtime factory, not another factory field for each model. Model identifiers, supported languages, artifact snapshots and actual provider construction remain in the compiled registration boundary. Recording admission freezes and validates the chosen model/backend/artifact under the capture lease, after permission prompts.

Folder import is an optional provider capability because the original download-oriented `prepare` operation cannot describe a user-selected model directory. `ASRService.importModel` owns admission, residency, cleanup and selected-provider reset. Onboarding and settings select a directory and present operation state; they do not duplicate model-store or resource-lifecycle work.

Appearance and localization use independent resource boundaries: a portable brand package and Apple's String Catalogs. Imported branding and user content remain data. Runtime appearance imports cannot change signed installation identity, credential namespaces, telemetry destinations or updater trust. See [branding](branding.md), [localization](localization.md) and the mandatory [architecture requirements](../../AGENTS.md#architecture-requirements-for-every-agent).

`DictationProviderRoute` is an operational snapshot, including its request credential. Both route resolvers use authoritative loaded keys; retained UI credential cache is presentation data only. Stop-time AI eligibility is checked against that same route and remains frozen while ASR finishes. Direct processing and local warming check the same existing fingerprint or private capability gate before transport.

Branding includes more than the visible name and icon. Before distributing or launching a branded app, separate its bundle identifier, settings and model-cache namespace, Keychain service identifiers, updater repository/feed, and analytics policy. Otherwise a rebranded build may share user state with FluidVoice or update itself back to an upstream build. Do not change every model-feed trust key merely for display branding; separate app updates from explicitly selected third-party model sources.

Store personal dictionaries, private audio, and proprietary weights outside Git from the start. Use ignored `private_assets/`, `models/`, or an authorized artifact store. Deleting a file in a later commit does not remove it from the history that would become public. Share public model metadata and synthetic fixtures only after checking their licenses and contents.

### Deliberate Pichi extensions

Pichi behaviour that departs on purpose from a parent mechanism it builds on. Each row names the parent mechanism, what Pichi adds, the product reason and where the code lives, so an update can check that the reason still holds.

| Parent mechanism | Pichi extension | Product reason | Where | Decided |
| --- | --- | --- | --- | --- |
| Command Mode screenshots and images (parent #1409): the model passes `imagePath` with a command, and after the command the image goes to the model with the next request. Only the command confirmation, which "Run without asking" skips, stands before the first screenshot, and a read-only command can attach any readable image | One consent per profile before the first screenshot or image is sent. A card in place of the command review offers "Allow and run", "Run without images" and "Cancel", also when commands run without asking; an image the user attaches asks with an alert; the approval menu has a switch. The answer is kept in the profile's defaults like the screen consents of Dictation (`dictationScreenContextEnabled`) and Edit Mode (`editModeReadsScreen`), not per provider or model, and stays out of settings backups. Without consent the command still runs, its capture is deleted unsent, no image goes to the model and the model is told it cannot see the screen. `imagePath` must name a regular file in Command Mode's capture folder (`CommandScreenshots.root`), checked without following links, or it is refused before reading with a localized note. Each capture is deleted right after it has been read, refused or left unused, and at launch what a quit or crash left in that folder is deleted off the main actor | Images of the user's screen leave the device only after explicit consent, like Dictation and Edit Mode | `CommandModeService+Pichi.swift`, `CommandImageCaptures.swift`, `CommandImageConsentViews.swift`; marked hooks in `CommandModeService.swift` (six lines), `CommandModeView.swift` (three lines) and `AppDelegate.swift` (one line) | 2026-12-12 (decision delegated by the owner, upstream sync to 39b49777b) |

## Upstream updates

Use one integration branch for each update batch. For a published release, pass its exact upstream tag:

```bash
bash scripts/dev/prepare-upstream-sync.sh v1.6.11
# Change into the absolute "Sync worktree" path printed by the helper.
git status --short
git diff --name-only --diff-filter=U
# Resolve conflicts there, stage the reviewed files and inspect the combined diff.
bash scripts/dev/check.sh
bash scripts/dev/macos.sh build
bash scripts/dev/macos.sh test
# Shared sources such as OnboardingComponents.swift also compile for iOS.
bash scripts/dev/mobile.sh build-for-testing
# Commit the pending merge, push the task branch to origin, and open a PR.
```

GitHub CLI may retain FluidVoice as its default repository. Pass `--repo Pichi-AI/pichi-voice` explicitly for PR creation, inspection, updates and merging. Use `repos/Pichi-AI/pichi-voice/...` for repository-specific `gh api` calls. Check both `origin` and the GitHub repository target before publication; the upstream Git push guard does not control GitHub API writes.

If the primary checkout is inside a macOS protected folder and the test host cannot open its source-relative fixtures, choose a Codex-managed worktree or set `PICHI_VOICE_WORKTREE_ROOT="$HOME/.codex/worktrees/pichi-voice"` for the sync command. Build and runtime fixtures must both be accessible. Do not bypass signing or edit the permission database to make tests run.

The helper fetches `origin/main`, `upstream/main` and upstream tags, then resolves the chosen target to an immutable commit SHA. A target outside fetched upstream main history is rejected unless it is an explicit canonical stable/beta app tag (`vX.Y.Z` or `vX.Y.Z-beta.N`) independently verified as a published nondraft release on official GitHub. This exception requires GitHub CLI access to `github.com/altic-dev/FluidVoice`, an uploaded nonempty `Fluid-oss-<version>.dmg` app image, and the authoritative exact tag ref, recursively peeled through at most eight annotated tag objects, matching the frozen local tag commit. Branches, SHA expressions, drafts, Windows/runtime artifacts, mismatches and API errors do not qualify. Common Git ancestry with downstream is still required. The default and inside-main paths do not need GitHub CLI. Before creating a worktree, the helper prints the downstream baseline, upstream target, fetched upstream main and common ancestor SHAs. If our main already contains that target, it exits without creating a worktree.

An update uses a unique task worktree at the reported downstream SHA and starts `git merge --no-ff --no-commit <upstream-SHA>`. Later changes to tracking refs cannot change either side of that attempt. The existing `new-worktree.sh` accepts an optional base ref for this purpose; its default still fetches and starts from the latest `origin/main`. The sync helper leaves every conflict unresolved and prints its path with the worktree location. It never commits, pushes or changes either repository's main branch.

Omitting the argument preserves the original `upstream/main` workflow. This intentionally includes the fetched main revision, which may contain commits after the latest release. To repeat an inside-main upstream selection later, use the recorded target SHA as the argument. For a release outside main, pass its exact release tag again; the helper rechecks its publication and identity. The helper will use the then-current downstream main. To reproduce both sides of an earlier attempt, create a new worktree with `bash scripts/dev/new-worktree.sh upstream-replay <recorded-downstream-SHA>` and merge the recorded upstream SHA there. Retain the full SHAs rather than relying on a tag or branch name that might move.

| Method | Role |
| --- | --- |
| Merge a pinned upstream release or main revision | Preserves ancestry and imports the selected batch; the helper defaults to main |
| Rebase | Only for unpublished task branches; do not rewrite the shared main branch |
| Cherry-pick | An urgent individual fix when a full update is unsuitable; record its upstream commit |

No branching strategy guarantees zero conflicts. Separate files and small integration points reduce their frequency and make conflict resolution reviewable. A clean Git merge also needs semantic review: upstream can change a contract without touching a downstream adapter's file.

For each batch, save a reviewable update report in `docs/development/` with:

1. The upstream release/ref, all baseline SHAs, integrated revision and release scope.
2. Every conflicted path, the reason both sides changed it, and the behavior preserved by the resolution. Review individual hunks rather than choosing an entire side automatically.
3. Concrete extension-boundary decisions. Check provider and meeting registries, model/artifact snapshots, cancellation, resource ownership, shared service operations, branding and localization. Refactor only when the conflict or contract change identifies a specific limitation; follow [AGENTS.md](../../AGENTS.md#architecture-requirements-for-every-agent).
4. Checks actually run against the combined result, with downstream and inherited upstream regressions listed separately. Recheck Codex files, private-data ignores, workflow guards and app/model update configuration. Reject duplicate Xcode build settings and verify the emitted Debug/Release bundle identities after version bumps; the [1.6.11 rehearsal](upstream-sync-1.6.11.md) found a silent identity override in an otherwise successful build.
5. Independent automated review of the integrated revision, corrected findings and remaining limitations. Portable checks include offline synthetic Git regressions for the sync helper; they do not compile the app or verify model inference.
6. Interactive evidence from the exact frozen signed revision when permissions, capture, typing, UI or model behavior is tested. Follow the signing and screenshot procedure in [Native acceptance](agent-workflow.md#native-acceptance). An earlier revision's permission or capture result cannot establish the new revision's result.

Portable checks and standalone projections establish only their reported scope, not compilation of the actual native app. Reuse actual pure declarations in test harnesses wherever possible and match the production immutable configuration contracts. After shared service or input changes, compare app and helper use of the same canonical formatter, fingerprint and prompt version across languages, time zones, fractional seconds and current, stale, absent and future values. Extend the existing input source boundary rather than duplicating an implementation. Complete the required actual native app and affected target builds available on the verification host before E2E, then freeze and verify the exact bundle and signature under the rules above. Record an unavailable build as an unresolved gate.

Native regressions can expose both integration bugs and stale expectations inherited from the current downstream baseline. Compare the exact changed declarations and use bounded baseline/current negative controls before changing a production policy. Pin a fixture's intended audio scope and speaker policy explicitly, then retain separate current-default assertions. Never relax timing bounds, privacy publication, attribution evidence or cancellation to make a suite pass. If a source projection needs a new constant or type, extract the actual shared declaration rather than copying a new magic value. The [1.6.12 update report](upstream-sync-1.6.12.md) records concrete examples and retained failures.

LLM semantic regression requires the captured default profile, a pinned model artifact and literal checks of state, tasks, owners, dates and supporting evidence, including negative controls for unsupported or contradicted claims. Independently audit the raw inputs and outputs. A runner's zero exit status, nonempty output, valid schema or citation membership cannot establish semantic correctness. A passing alternative or larger model does not erase a failed default profile case or authorize a silent preference change. Keep experiments bounded and retain failed raw outputs with their profile, artifact, prompt and source provenance in ignored local storage; committed reports must exclude private content.

Changes to model, verification proof or cache formats require compatibility with earlier data and checks that stored versions are current, as well as resource ownership, joined cancellation and chronology regressions. Cover stale or missing proof and reordered or future timestamps where those states enter the contract. Reuse the existing service and input source operations so app, helper and tests agree on the immutable attempt and its evidence.

A local Codex thread automation checks published stable and beta/prerelease macOS application releases daily and prepares a separate review branch/draft PR when needed. Read all GitHub release pages, excluding drafts, Windows builds and runtime/artifact releases. Keep checking the stable channel even when a newer beta exists. Compare semantic versions and ancestry, peel annotated tags to exact commits, and deduplicate both main and open PRs by SHA. Consolidate related releases only when the newest published target contains the others; never import unpublished main commits as a release update or roll back a newer integrated version. The automation requires the local execution host and repository access. It does not auto-merge or ship. The repository helper also supports manual checks independently of that app-local schedule.

### Partial ports open until the next update

The next update is a merge, so it brings back every parent hunk that a partial cherry-pick left out, without a conflict wherever Pichi did not touch the same lines. Each omission is listed here and settled in the update report of the batch that contains the parent commit.

| Parent commit | Left out of the Pichi port | At the next update |
| --- | --- | --- |
| 87fbef8ba (#1382) | The `TerminalService` rewrite and `TerminalServiceTests.swift` | Keep Pichi's `TerminalCommandExecution` (process group, drained pipes, cancellation). The parent's `testBackgroundedChildDoesNotHoldResult` is adapted (see the test exception table); its other cases (pipe overflow, timeout, responsive main actor, stderr and exit code, launch failure) can run against Pichi's service. |
| 91d3b7191 (#1407) | Merged in the upstream sync to 39b49777b: template summaries no longer hold the audio lease, so dictation stays available during on-device summaries, with Pichi's private-profile admission on top | Pichi's grounded summary path is unchanged and still holds the audio lease; whether it should follow #1407 is an open product decision. Private AI cleanup still waits for an on-device summary. |
| 1bf1eac73 (#1406) | The RAM-scaled meeting audio memory cap applies to eager `materialize` only | Pichi's bounded `makeReplay` is unchanged, so replay memory stays bounded as [Recording reliability](recording-reliability.md) requires. |
| ae8a2542a (#1420) | Merged in the upstream sync to 39b49777b: every date comparison, the parent's test additions and the `nm -u` guard, applied to Pichi's reorganized `SettingsStore`, `TranscriptionHistoryStore`, `DictionaryAudioLearningService` and `MeetingSessionCoordinator` code, plus the Pichi-only `DictionaryAudioLearningService` expiry check | About 45 Pichi-only `Date` comparisons outside the parent's files (for example in `PichiCloudPublicationService`, `AccountLegacyTransport` and `UpdateDMGStager`) can still crash on those betas. Converting them is a separate Pichi change. |

## Embedded dictation cleanup

The public FluidVoice source supplies `PrivateAIProviderFeatureProviding` and `PrivateAIIntegrationProviding`, but does not supply the private Fluid Intelligence inference engine. The downstream registers S1-mini by Superwhisper through those contracts and bundles llama.cpp in the small `Vendor/NativeTextInference` package. This package owns native pointers, greedy decoding, exact context accounting, UTF-8 streaming and joined cancellation. It does not start a local HTTP server or require Ollama or LM Studio.

S1-mini is the default registered dictation cleanup model. Onboarding and Settings share the existing preparation, verification, activation and resource-coordination operations. Its task catalog contains dictation only; meeting summaries, edit instructions and commands continue to use their existing providers. Supported runtimes and acceleration controls come from feature capabilities, so common orchestration does not branch on a model identifier. Model presentation metadata lives with the registered descriptor. The existing private build bridge retains its conditional registration.

The artifact is the smallest author-published GGUF, `superwhisper/s1-mini-GGUF/s1-mini-q4_k_m.gguf`, pinned to Hugging Face revision `34add00a48a2e5d24e5a4ee5405a99620a3a240c`. It contains 484,219,808 bytes and has SHA-256 `3b41ebe2502cbd03e811d5d16b022f5ab551eda58d62597d152f89535003c634`. Downloads use the existing progressive downloader, bounded file validation and atomic installation in the trusted application storage namespace. Model weights remain outside Git. Verification fingerprints bind the model, runtime, version and digest.

The adapter follows the [author's exact prompt format](https://huggingface.co/superwhisper/s1-mini-GGUF#input-format), including the styling controls, non-thinking assistant prefix and greedy decoding. It accepts transcripts in any language without a language filter. Language quality must be evaluated using actual model outputs; the multilingual base alone does not establish cleanup quality after fine-tuning. Empty output is valid for filler-only input. Input or output limit errors must not publish partial cleanup.

The shipped Russian speech route selects GigaAM for a fresh installation. Existing saved engine choices retain their migration behavior. GigaAM's existing provider prepares the platform's public default through the ASRService operation used by Settings and onboarding: the Core ML FP16 package on the Neural Engine on macOS, and the Q8_0 GGUF on CPU on iOS. CPU fallback uses the same files and reports unavailable accelerator, accelerator failure or insufficient current process headroom. Compiled Core ML graphs are kept at a stable path in the app's caches, like FluidAudio's compiled Cohere and LS-EEND models. Older ONNX exports remain registered for explicit imports and pinned jobs. Its native inference contract is unchanged. The public HF export is the default source even when old imported weights exist. A verified folder import explicitly selects that export, and the shared model-source operation restores the public default without deleting imported files. The public export reports no EOU capability. A synthetic Russian WAV can be tested through FileTranscriptionService followed by DictationPostProcessingService, using opt-in local paths and actual GigaAM and S1-mini weights.

The native runtime release and checksum are pinned in the vendor package. S1-mini's full license and attribution notice, plus llama.cpp's MIT license, are included in the app's `Notices` resources. Preserve these when distributing a build.

## First implementation sequence

1. Establish and verify an unchanged upstream macOS build.
2. Add the Pichi identity layer and separate application identity without renaming the codebase.
3. Add one Russian model provider and test its compatibility, quality, and latency.
4. Adapt a dictionary using approved fixtures and keep personal profiles local.
5. Complete an upstream update rehearsal and macOS regression run before adding more providers.

Measure Russian transcription on consented or public recordings with human-checked reference text. Compare word/character error rate, names and domain terms, dictionary behavior, latency, memory, cancellation, and long-audio handling. A model should not be called better merely because it supports Russian.

## See also

- [Development setup](codex.md)
- [Agent instructions](../../AGENTS.md)
- [Least-change refactoring review](least-change-refactoring.md)
- [Upstream FluidVoice](https://github.com/altic-dev/FluidVoice)
- [License](../../LICENSE)
