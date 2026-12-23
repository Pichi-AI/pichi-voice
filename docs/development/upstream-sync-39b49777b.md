# FluidVoice sync to 39b49777b (step 1)

## 1. Status

Parent commits 1 to 40 after v1.6.13 (up to `39b49777b`) are merged into the Pichi branch `claude/nice-antonelli-26ca95`; the last merge is `181717d7a`. Every chunk was committed on its own, with no conflict markers left and no unmerged paths. The branch conflicts with `39b49777b` in 0 files. Two commits after the merges fix what the L2 gate and the independent review found: `1111e05ef` (tests and probes) and `6054a5a3d` (review findings). `c234bc81a` adds service-level checks of Command Mode's retry without an image. The L2 gate passed at `6054a5a3d`, and L1 with coverage passed at `c234bc81a` and again at `b9cbb2a72`, after the section 11 work (Command Mode consent, the restore of formatting-only lines and the merge of PR 246's head `290d6835f`). Tests for the new code followed in three lanes (22 classes); one of them found a merge regression in the meeting summary type, fixed in `4a55f26af`. The L2 gate with coverage at `f205ab9fe` passed every step but XCTest, where two of the new file page tests failed only in the full run. A bisection found the cause in those tests: they kept the file history store from before the run, and `PichiCachedPageTests`, earlier in the run, empties the per-profile object cache, so the page showed another store. `439f3b8bd` fixes the tests (test code only), and the gate's XCTest part with coverage passed at `439f3b8bd`. Changed-line coverage since `290d6835f` rose from 52.7 to 77.5 percent. A manual CI run on `3533f705a` then failed in the macOS XCTest job only, on 8 new tests. Five began English test meetings under the runner's fresh settings, which select the Russian-only GigaAM model, so the start check deferred their transcription; three UI tests did not find text that SwiftUI on macOS 27 draws without a text field. `d6cec74a0` gives the coordinator doubles their own English speech settings (reproduced locally by pinning GigaAM), and `b89de4170` and `b20649974` read the macOS 27 text (not reproducible on the local macOS 26 machines, so only CI checks them). Twelve new test files cover changed lines that no test ran. The gate's XCTest part with coverage passed at `96c493453` (4655 tests, 0 failures), and changed-line coverage reached 81.4 percent, above the 80 percent gate. A second manual CI run, on `bcce95079`, passed every job but macOS XCTest, where the five recording tests passed and only the three macOS 27 UI tests failed: they now found the drawn text, but SwiftUI leaves its selection manager in the API's default editable mode on read-only text, so the read-only lookups skipped it. `c00374c19` lets drawn text answer only read-only lookups (test code only), and the third manual run, on `fc540a395`, passed every job. PR 246's branch then took `main` `99418c7ea` (PRs 243, 249, 251, 252, 255, 260 and 231). `ee907ba3a` merges its head `7e654ea13` here, with one conflict in the dictionary view and the mobile source lists regenerated (section 8); the fourth manual run, on `752c118e3`, passed every job. The gate's XCTest part with coverage against `7e654ea13` passed at `752c118e3` (4702 tests, 0 failures), and changed-line coverage is 81.7 percent; PR 249's hardware-bound list leaves 6 capture lines out of the gate. On 2026-12-18 PR 245 reached `main` with the 0.5.3 batch (PR 266), and PR 246's branch took that `main`. `7b5d25dbf` merges its head `49556f7ce` here: 13 files conflicted (section 8). The 39 XCTest classes of the code both sides changed, L0, the 22 probes whose sources or checks touch this merge and the gate's XCTest part with coverage against `49556f7ce` passed at `7b5d25dbf` (4788 tests, 0 failures), and changed-line coverage is 81.8 percent. `fe8859c5f` adds a test of the on-device summary failure log, the one line of new Pichi code in the merge that no test ran apart from a toolbar line of `ContentView.swift`. The fifth manual run, on `78ffa1d38`, passed every job. An independent review of the Pichi work before that merge found no important issue (section 9). On 2026-12-21 `92766f1aa` merged the combined alignment branch `7d5970185` (PRs 246, 256 and 257 with `main` `1d508fd5e`), and `8769a6eb6` took the parent's window material (section 4). `93c5e765d` lets two hosted tests find SwiftUI text and buttons on macOS 26 (section 7). All three are on a local branch only. There the app builds for macOS and iOS, and the 257 affected XCTest classes, the 53 affected probes, L0 and the iOS tests passed (section 8). The full gate with coverage runs once, on the release branch that takes this merge. Every check with its revision is in section 8. Native UI, signed builds, devices and real inference are not verified (section 10). The branch is published as a draft pull request stacked on PR 246. Of the section 11 work only the native screenshots of the Command Mode consent remain; the pull request leaves draft after them. Steps 2 and 3 (v1.6.14 and the newer parent head) are not started.

## 2. Immutable inputs

| Input | Revision |
| --- | --- |
| Downstream baseline (alignment head, contains the alignment refactor) | `974037d57` |
| Later alignment heads merged in | `b9eec82f7` (merge `ef7b06a1a`), `c5d8f8c92` (PR 246 head, merge `45fdaf42a`) |
| Common ancestor with the parent | `9912eca0d` (v1.6.13) |
| Upstream target | `39b49777b` (parent commit 40 after the last sync) |
| Fetched `upstream/main` at the time | `c5470d03b` |
| Outside this report | v1.6.14 (`abbf49907`) and four later commits: steps 2 and 3, they need the owner's go-ahead |
| Branch | `claude/nice-antonelli-26ca95` locally, published as `codex/upstream-sync-39b49777b-20261211`: draft PR 254 with base `codex/alignment-refactor-c0ae715d35` (PR 246, merged in at its head `49556f7ce`, which carries `main` `267a86083`, version 0.5.3). The merge with the combined alignment branch is on the local branch `codex/upstream-sync-on-parts-2-4-20261221` |

Commits on the branch, first parent order (from `git log --first-parent 974037d57..HEAD`; commits that change only this report or `docs/development/upstream.md` are left out):

| Merge | Content | Parent range or head |
| --- | --- | --- |
| `4bd47db91` (A1) | parent commits 1 to 7 | to `130ee2d6a` |
| `65be7b5dd` (A2) | parent commits 8 to 17 | to `8213223ea` |
| `ef7b06a1a` | alignment refactor head | `b9eec82f7` |
| `62ee0adda` (B) | parent commit 18, #1385 SwiftFormat | `7d6eb16e7` |
| `8cf86aefe` | Pichi commit: register the parent's shortcut routing harness, mark a guarded force unwrap | not a merge |
| `4bf7ed3b1` (C1) | parent commits 19 to 29 | to `9746322ca` |
| `45fdaf42a` | alignment refactor head | `c5d8f8c92` |
| `181717d7a` (C2) | parent commits 30 to 40 | to `39b49777b` |
| `1111e05ef` | Pichi commit: tests and probes the gate found failing (section 8) | not a merge |
| `6054a5a3d` | Pichi commit: fixes for the review findings (section 9) | not a merge |
| `c234bc81a` | Pichi commit: Command Mode image retry checks in the `command_cancellation` probe | not a merge |
| `302fa7e10` | `main` (PR 247 and PR 250) | `ac1649a68` |
| `4ae846091`, `765d32475`, `2a8fe51d6` | Pichi commits: two adapted parent tests reduced to the smallest change, and a Pichi test of a failed metadata save at recording start (section 7) | not merges |
| `67765ef46` | PR 246 head | `290d6835f` |
| `7a8489995` | Command Mode capture folder and image consent (section 11) | `58a7abf8c` |
| `c891ca1d4` | restore of the Pichi lines the SwiftFormat merge only reformatted (section 8) | `b62a14339` |
| `b9cbb2a72` | Pichi commit: the explicit element type of the read-only command list | not a merge |
| `a51bd78c8`, `79011a753`, `dc19d0721` | tests for the new code: services, app pages, meeting interface (section 7) | `96eb35757`, `6db02cbf6`, `9a6efa16f` |
| `4a55f26af` | Pichi commit: a meeting shows its running job's summary type without replacing the saved type | not a merge |
| `419217139` | Pichi commit: the file page tests wait for the page instead of fixed pauses | not a merge |
| `439f3b8bd`, `69dc66186` to `96c493453`, `c00374c19` | Pichi commits: test fixes and tests of changed lines that the gate and the CI runs asked for (sections 7 and 8) | not merges |
| `ee907ba3a` | PR 246 head with `main` `99418c7ea` (PRs 243, 249, 251, 252, 255, 260 and 231) | `7e654ea13` |
| `7b5d25dbf` | PR 246 head with `main` `267a86083`, version 0.5.3 (PR 266: PRs 241, 245, 259, 261, 262 and 265) | `49556f7ce` |
| `fe8859c5f` | Pichi commit: a test of the on-device summary failure log (section 7) | not a merge |
| `92766f1aa` | PRs 246, 256 and 257 joined with `main` `1d508fd5e` (PRs 248, 267 and 268) and two fixes: the meeting window after Stop, and the message about an old copy of the meeting skill | `7d5970185` |
| `8769a6eb6` | Pichi commit: the parent's window material behind the sidebar, taken back by the last row (section 11) | not a merge |
| `93c5e765d` | Pichi commit: hosted tests find SwiftUI text and buttons on macOS 26 (section 7) | not a merge |
| `a30d1c38d` | Pichi commit: a test of notes typed while the finished meeting is saved (section 7) | not a merge |
| "Use the window chrome of FluidVoice 1.6.14" | Pichi commit: one solid color behind the sidebar and the title bar, the panel button in the title bar (section 11) | not a merge |

The branch was first fast-forwarded to `c6eea7f40` (PR 246 at that time). The sync PR 254 stacks on the refactor PR 246, which is not merged. PR 245 is in `main` since 2026-12-18.

## 3. Owner decisions (2026-12-11)

| Topic | Decision |
| --- | --- |
| Local API | Use the parent's Hummingbird server (#1346). Re-add only Pichi extensions |
| Outdated template summaries | As the parent does (#1356). Pichi's citation check for grounded summaries stays |
| CLI name (#1437) | «Сделай pichivoice». `fv-serve` stays as a symlink |
| #1363 (stop and transcribe when the meeting app quits) | «Оставь как в Pichi, запись до остановки». Pichi keeps recording until the user stops, even when the meeting app quits |
| Budget | Up to the end of step 1 (this report) |

## 4. Conflicts

Git counts per chunk. The hunk counts are from the conflict tables saved at merge time. Chunk B has no hunk count in the saved list. The four hand-resolved chunks add up to 127 files and 382 hunks (files can repeat across chunks). That is not the single-merge figure of 137 files and 371 hunks measured for `974037d57` against `39b49777b`, because the chunks start from different bases.

| Chunk | Conflicted files | Hunks |
| --- | --- | --- |
| A1 | 20 | 73 |
| A2 | 30 | 86 |
| B | 67 | formatting only, not counted |
| C1 | 31 | 120 |
| C2 | 46 | 103 |

### A1 (`4bd47db91`): Local API, CLI, summaries, dictionary

| Path | Hunks | Why both sides changed it, and what stays |
| --- | --- | --- |
| `README.md` | 13 | Parent README rewrite. Pichi's product README kept |
| `Sources/Fluid/Services/FluidServe/FluidServeCommand.swift` | 10 | Parent dropped `customPrompt`, added `outdatedSummaries` (#1356). Pichi's checked readers, consent reader, size caps and grounded "sources" summary with citation check stay |
| `Sources/Fluid/Services/Meeting/MeetingSummaryController.swift` | 6 | Parent's app-wide `MeetingSummaryGeneration`. Pichi's profile-safe refresh, admission at job start, profile-switch cancel and clear, encrypted meetings in one in-memory slot (never written), shared `MeetingSavedSummary` type |
| `Sources/Fluid/UI/MeetingSummaryView.swift` | 6 | Parent's generation calls and guards. Pichi's saved kind preference, empty-prompt guard, ASR fallback. The merge showed a running job's kind by setting the saved preference, which replaced the type the user chose; `4a55f26af` shows it on that meeting's page only |
| `Sources/Fluid/UI/MeetingTranscriptionView.swift` | 5 | Parent's summary resume block inside Pichi's pre-seeded `privateState` |
| `Sources/Fluid/UI/MeetingSessionCanvases.swift` | 5 | Both `onSetLocalUserSpeaker` and `resumesSummary`. Pichi's `visibleDocumentSection` (live grounded summary wins). Parent's edit-only-when-quiet gate |
| `Sources/Fluid/Services/FluidServe/FluidServeMeetings.swift` | 5 | Same as `FluidServeCommand.swift`: #1356 on Pichi's checked readers |
| `Sources/Fluid/Services/LocalAPI/LocalAPIServer.swift` | 4 | Parent's Hummingbird server, all `NWListener` code dropped. Pichi adds `stop()` returning a joinable `Task` |
| `Tests/FluidDictationIntegrationTests/MeetingAPIControllerTests.swift` | 3 | Parent's imports and `try await`. NWListener-only `LocalAPIRequestLifetimeTests` deleted. Pichi's system-audio test keeps (with `try`) |
| `Sources/Fluid/Services/ASRService.swift` | 2 | Pichi's `DictionaryReplacementTrace` call also passes the parent's `onInitialReplacement` |
| `Sources/Fluid/ContentView.swift` | 2 | Parent's `PendingAIReprocess`. Pichi's private-output wrapper around the dictionary reprocess |
| `Sources/Fluid/UI/CustomDictionaryView.swift` | 2 | Parent's `manualDraft`, case-aware duplicate check. Pichi's brand placeholder and acoustic-only training |
| `Tests/FluidDictationIntegrationTests/MeetingSummaryProviderTests.swift` | 2 | Parent bodies kept unedited. `MeetingSavedSummary` init defaults the prompt version instead of editing the parent fixtures |
| `Sources/Fluid/Services/LocalAPI/LocalAPIRouter.swift` | 2 | Parent's file. Pichi's profile gate on the main actor before and after the handler (503) and `Cache-Control: no-store` |
| `Fluid.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved` | 1 | Pichi's 17 pins plus the parent's 21 Hummingbird pins. Re-resolved later |
| `Sources/Fluid/Services/Meeting/MeetingProcessingConfiguration.swift` | 1 | Parent's `caseSensitive` inside Pichi's fingerprint helper |
| `Sources/Fluid/Services/LocalAPI/LocalAPIModels.swift` | 1 | Parent removed `wireHeaders` and `reasonPhrase`. Pichi's profile-scoped `Configuration.current` stays |
| `Sources/Fluid/Services/FluidServe/FluidServeSkill.swift` | 1 | Parent's new wording with `\(appName)` instead of "FluidVoice" |
| `Sources/FVServe/main.swift` | 1 | Parent's change, with the same name constant approach as the command file |
| `Package.swift` | 1 | Pichi's local packages plus `hummingbird` 2.28.1 |

The Xcode project file merged cleanly as exactly the parent's 20 Hummingbird lines.

### A2 (`65be7b5dd`): meetings home, navigation, shortcuts, backups

| Path | Hunks | Why both sides changed it, and what stays |
| --- | --- | --- |
| `Sources/Fluid/UI/MeetingTranscriptionView.swift` | 25 | Parent's route API and meeting home list (#1365) inside Pichi's concealment. A profile switch closes an open meeting. Home actions run only for the current profile stamp |
| `Sources/Fluid/UI/ChangelogView.swift` | 9 | Parent's centered layout (#1383). Pichi's note parser, anchors and link gate. Parent's lead-in bolding reimplemented on the parsed text |
| `Sources/Fluid/ContentView.swift` | 9 | Parent's Button sidebar rows and toolbar (#1380). Pichi labels, `fluidViewport()`, training window observers, private-profile and lifecycle guards |
| `Sources/Fluid/UI/SettingsView.swift` | 4 | Parent's per-shortcut style and Auto-send. Pichi's documentation button, localization, backup confirmation with locale-aware date |
| `Sources/Fluid/UI/MeetingRecordingPill.swift` | 4 | Parent's draggable, dismissible pill (#1368). Pichi's theme, localization, mute indicator |
| `Sources/Fluid/UI/WelcomeView.swift` | 3 | Parent's memory-aware recommendations. Pichi's default-language routes with fallback |
| `Sources/Fluid/Theme/Components/FluidPageLayout.swift` | 3 | Parent's prewarm state and toolbar anchor. Pichi's paired-foreground key |
| `Sources/Fluid/Persistence/BackupService.swift` | 3 | Parent's `autoSendDictationShortcuts` and `fileTranscriptionHistory` (#1325). Pichi's provider options, credential redaction, profile-bound stores |
| `Sources/Fluid/UI/OnboardingAIEnhancementStepView.swift` | 2 | Parent's research-preview caption and model name. Pichi's font role and theme ink |
| `Sources/Fluid/UI/FileTranscriptionView.swift` | 2 | #1324 (speaker labels for video, toggle) taken fully |
| `Sources/Fluid/Services/Meeting/MeetingCaptureEngine.swift` | 2 | Pichi's `contentFilter` and unbounded recovery. Error enums live in `MeetingCaptureControlling.swift` |
| `Sources/Fluid/Services/FileTranscriptionService.swift` | 2 | #1324 taken fully |
| `scripts/test_stats_snapshot.sh` | 1 | Parent's script. Fails as before this chunk (see section 12) |
| `Tests/run_meeting_picker_tests.py` | 1 | Source list and stubs follow the parent's new cases |
| `Tests/run_meeting_computer_audio_tests.py` | 1 | Same |
| `Tests/run_history_persistence_tests.sh` | 1 | Same, plus `HistorySearchRevision.swift` |
| `Tests/run_history_decode_recovery_tests.sh` | 1 | Same |
| `Tests/run_file_transcript_rename_tests.sh` | 1 | Same |
| `Sources/Fluid/UI/MeetingDetectionPrompt.swift` | 1 | Meeting lane. No separate note recorded |
| `Sources/Fluid/UI/AISettings/AIEnhancementSettingsViewModel.swift` | 1 | Pichi's profile-owner pruning, then the parent's `needsSettingsReload` |
| `Sources/Fluid/Services/OnboardingAISetupController+Live.swift` | 1 | Pichi's `recommendedModelID()` kept |
| `Sources/Fluid/Services/Meeting/MeetingSessionCoordinator.swift` | 1 | Coordinator keeps both events (`sourceApplicationEnded` and Pichi's) |
| `Sources/Fluid/Services/Meeting/MeetingModels.swift` | 1 | Meeting lane. No separate note recorded |
| `Sources/Fluid/Services/LocalParakeetModelLoader.swift` | 1 | Pichi's version (platform compute units, brand text). Otherwise identical to the parent's |
| `Sources/Fluid/Services/GlobalHotkeyManager.swift` | 1 | Pichi's `activeRecordingActionSelections` plus the parent's `shortcutForCurrentRecordingAction` |
| `Sources/Fluid/Services/FluidAudioProvider.swift` | 1 | Parent's call plus Pichi's configuration argument |
| `Sources/Fluid/Persistence/TranscriptionHistoryStore.swift` | 1 | Pichi's `replacingFinalText`. Parent's `HistorySearchRevision.afterRestore` |
| `Sources/Fluid/Persistence/SettingsStore.swift` | 1 | Backup payload ends with `autoSendDictationShortcuts`, then Pichi's `providerConnectionOptions` |
| `README.md` | 1 | Pichi's kept |
| `Package.swift` | 1 | Pichi's resources plus the parent's `FluidSpeechProPreprocessor.mlpackage` (#1366) |

### B (`62ee0adda`): #1385, the parent's repo-wide SwiftFormat commit

All 67 conflicts are formatting only. The merge takes Pichi's side of every file and runs SwiftFormat 0.61.1 (the version the parent's CI pins) with the unchanged `.swiftformat`. The replay reproduces the parent's own commit exactly: 0 of 231 Swift files differ when run on the parent's side. Pichi lines in those files now follow the parent's format, so later parent changes conflict less.

Hand-resolved: `README.md` and `CONTRIBUTING.md` stay Pichi's (the parent recommends Homebrew SwiftFormat, which formats differently from the pinned 0.61.1). `.gitignore` keeps Pichi's whitelist and adds the parent's Python bytecode rules. `Tests/run_meeting_backup_refresh_tests.py` uses the parent's shared `swift_source.declaration` and keeps Pichi's `array_literal` helper. Replay script: `.build/upstream-sync-20261210/chunk-b-replay-format.sh` (ignored folder).

All 67 conflicted paths:

- Root: `.gitignore`, `CONTRIBUTING.md`, `README.md`, `Tests/run_meeting_backup_refresh_tests.py`
- Sources/Fluid: `ContentView.swift`
- Persistence: `DictationAudioHistoryStore.swift`, `DictionaryCorrectionArchive.swift`, `KeychainService.swift`, `TranscriptionHistoryStore.swift`
- Services: `ASRService.swift`, `DictationMuteTimeline.swift`, `DictionaryAudioInspection.swift`, `DictionaryAudioLearningService.swift`, `DictionaryExperimentalMatcher.swift`, `DictionaryNegativeExamples.swift`, `DictionaryPronunciationExperiment.swift`, `FluidAudioProvider.swift`, `FluidServe/FluidServeCommand.swift`, `PrivateAIProvider.swift`, `PronunciationDictionaryStore.swift`, `SimpleUpdater.swift`, `SpeechModelInstallationSnapshot.swift`, `TranscriptionProvider.swift`
- Services/Meeting: `AEC/MeetingAECOutputRouteClassifier.swift`, `Backend/MeetingAnalysisManifest.swift`, `Backend/MeetingAudioFilePCMChunkSink.swift`, `Backend/MeetingParakeetNemotronRuntime.swift`, `Backend/MeetingTranscriptAssembler.swift`, `Backend/MeetingTranscriptionBackend.swift`, `Backend/MeetingUnitEchoVerdictProvider.swift`, `LiveTranscription/MeetingLiveModels.swift`, `LiveTranscription/MeetingLiveTrackEngine.swift`, `MeetingCaptureEngine.swift`, `MeetingInstalledCallApplications.swift`, `MeetingMicrophoneCapture.swift`, `MeetingModelResidencyCoordinator.swift`, `MeetingModels.swift`, `MeetingPostProcessing.swift`, `MeetingProcessingConfiguration.swift`, `MeetingProcessingPipeline.swift`, `MeetingSessionStore.swift`, `MeetingSpeechActivityDetector.swift`
- Theme: `ThemeEnvironment.swift`
- UI/AISettings: `AddProviderSheet.swift`, `DictationScreenContextSettings.swift`, `FluidIntelligenceModelCarousel.swift`, `PrivateAIModelPresentation.swift`, `PrivateAISettingsController.swift`, `ProviderModelVerificationStore.swift`, `ProviderSetupDraft.swift`
- UI: `AISettingsView+AIConfiguration.swift`, `AISettingsView.swift`, `CustomDictionaryView.swift`, `DictionaryAudioInspectionView.swift`, `FeedbackView.swift`, `FileTranscriptionView.swift`, `MeetingAssignSpeakersSheet.swift`, `MeetingModelSettingsSection.swift`, `MeetingSessionCanvases.swift`, `MeetingTranscriptionView.swift`, `OnboardingAIEnhancementStepView.swift`, `OnboardingPolishPracticeView.swift`, `OverlayCaptionView.swift`, `TranscriptionHistoryView.swift`
- Views: `AutomaticDictionaryCorrectionOverlay.swift`, `BottomWaveformView.swift`, `CommandSessionSidebar.swift`

Every Swift path above is under `Sources/Fluid/` with the folder shown.

Follow-up commit `8cf86aefe` registers the parent's shortcut routing harness in the standalone runner (probe counts 127 and 79) and puts a swiftlint disable with a reason on a guarded force unwrap.

### C1 (`4bf7ed3b1`): file transcription library, notes, on-device summaries

| Path | Hunks | Why both sides changed it, and what stays |
| --- | --- | --- |
| `Sources/Fluid/UI/FileTranscriptionView.swift` | 28 | Parent's library redesign (#1425): home list, full-page transcript, speaker sheet. Pichi's concealment, guards on every action, joined transcription, immutable export document, theme roles, localization |
| `Sources/Fluid/UI/MeetingTranscriptionView.swift` | 16 | Parent's notes (#1432) and dashboard route (#1411). Pichi's profile-fenced history snapshot (`applyCommitted`), notes never loaded for concealed meetings, `flushAndWait` before gated actions |
| `Sources/Fluid/ContentView.swift` | 14 | Parent's fixed sidebar and collapsed rail (#1421). Pichi's localized titles, theme roles, documentation button. Pichi's `fluidViewport()` on the two columns dropped |
| `Sources/Fluid/UI/MeetingSessionCanvases.swift` | 10 | Parent's Captions/Notes tabs, notes in processing and failure canvases, paragraph Edit button. Pichi's concealment, pending speech, summary tab forced while a summary runs |
| `Sources/Fluid/Services/Meeting/MeetingSummaryController.swift` | 5 | #1407: on-device summary takes no audio lease. Pichi's profile admission, optional-work drain, grounded-summary overload (moved to `PichiMeetingSummaryController.swift`) |
| `Sources/Fluid/Services/Meeting/MeetingSessionCoordinator.swift` | 4 | #1432 saves through `saveCarryingLiveNotes`. #1407 `summaryInProgress`. iOS arbiter init split with `#if os(macOS)` |
| `Sources/Fluid/Services/Meeting/MeetingModelResidencyCoordinator.swift` | 4 | #1407 exempt owners. Pichi's idle preparation, priority admissions, idle transfer. Pichi owners still refused during a summary |
| `Tests/FileTranscriptRenameTests.swift` | 3 | Parent body plus in-memory defaults (a parent test body change, see section 7) and Pichi relative-date checks |
| `Sources/Fluid/UI/CustomDictionaryView.swift` | 3 | Parent's home list and add-word page (#1396). Drawer removed as in the parent. Pichi's guards, saved-voice summaries, training request |
| `Sources/Fluid/Services/TerminalService.swift` | 3 | Pichi's `TerminalCommandExecution` kept. Parent's `@concurrent` and class modifier taken (#1382) |
| `Sources/Fluid/Services/Meeting/MeetingTranscriptExporter.swift` | 3 | Markdown and JSON gain notes. Pichi's protected portable export has none (free text, not redacted) |
| `Sources/Fluid/Services/LLMClient.swift` | 3 | All hunks take Pichi's side: it already holds #1382 plus the native Ollama path |
| `Sources/Fluid/Services/FluidServe/FluidServeMeetings.swift` | 3 | Parent's notes helpers. Summary input built once in `MeetingSummaryInput` |
| `Tests/FluidDictationIntegrationTests/MeetingRecoveryTests.swift` | 2 | Pichi's stub kept. Failure canvas calls get the new `notes` argument. Parent's notes test adapted (section 7) |
| `Sources/Fluid/UI/MeetingWorkspaceComponents.swift` | 2 | Parent's `MeetingDocumentSection`. Pichi's localized tab text |
| `Sources/Fluid/UI/MeetingSummaryView.swift` | 2 | #1407 calls without `asr:`. Pichi's click-time prompt snapshot |
| `Tests/run_file_transcript_rename_tests.sh` | 1 | Pichi source list plus `FileTranscriptModels.swift` |
| `Tests/FluidDictationIntegrationTests/SpeakerTurnMergingTests.swift` | 1 | Union of the export key allow-list (`applicationAudioScope` and `notes`) |
| `Tests/FluidDictationIntegrationTests/MeetingSummaryProviderTests.swift` | 1 | Pichi's language test plus the parent's notes prompt test |
| `Tests/FluidDictationIntegrationTests/MeetingSummaryInputTests.swift` | 1 | Parent's tests verbatim, Pichi's drain tests kept |
| `Tests/FluidDictationIntegrationTests/MeetingAPIControllerTests.swift` | 1 | Pichi's test plus the parent's `testListFlagsMeetingsWithNotes` |
| `Tests/FluidDictationIntegrationTests/FluidServeTests.swift` | 1 | Pichi's tests plus the parent's notes tests. A Pichi test now expects the outdated line |
| `Sources/Fluid/UI/MeetingHomeList.swift` | 1 | Pichi's row text type announces notes ("Has notes") |
| `Sources/Fluid/UI/DictionaryWordWizard.swift` | 1 | Parent's `.fluidGlassAction()`. Pichi's accessibility value |
| `Sources/Fluid/Services/Meeting/MeetingPostProcessing.swift` | 1 | Parent's `inputTooLarge` text through `AppLocalization` |
| `Sources/Fluid/Services/Meeting/MeetingModels.swift` | 1 | Parent's `normalizedNotes` and Pichi's `savesAudio` in one extension |
| `Sources/Fluid/Services/Meeting/Backend/MeetingEpochAudioMaterializer.swift` | 1 | #1406 RAM-scaled limit on the eager `materialize` only. Pichi's bounded replay untouched |
| `Sources/Fluid/Services/FluidServe/FluidServeSkill.swift` | 1 | Parent's notes wording with `\(appName)` |
| `Sources/Fluid/Services/FluidServe/FluidServeCommand.swift` | 1 | `meet show --json` gains `notes` |
| `Sources/Fluid/Services/DictationPostProcessingService.swift` | 1 | #1407: the summary gate moves into the Private AI branch. Pichi's Ollama prewarm stays optional work |
| `Sources/Fluid/AppDelegate.swift` | 1 | Both kept: flush notes, then Pichi's updater shutdown, then pending writes |

### C2 (`181717d7a`): Command Mode images, CLI, calendar, analytics, window refresh

| Path | Hunks | Why both sides changed it, and what stays |
| --- | --- | --- |
| `README.md` | 13 | Pichi's text unchanged plus one new section "Pichi Voice CLI on Mac". `README.ru.md` gets the Russian section |
| `Sources/Fluid/UI/MeetingSessionCanvases.swift` | 9 | Parent's pinned header, calendar chip and invitee line (#1444, #1452). They sit inside Pichi's concealment guard. Parent's speaker "Rename" item not taken |
| `Tests/FluidDictationIntegrationTests/FluidServeTests.swift` | 7 | Parent's #1437 and #1490 tests with the parent's paths. The bundled command test runs its copy inside Pichi's isolated fixture app (section 7) |
| `Sources/Fluid/UI/MainSidebarRow.swift` | 6 | Parent's `highlightInset` and 8 pt corners. Pichi theme roles instead of `Color.primary` tints |
| `Sources/Fluid/Services/Meeting/MeetingSessionCoordinator.swift` | 6 | Parent's calendar properties and start path. Pichi's pending speech and init parameters. #1420 on Pichi's sweep sites |
| `Sources/Fluid/Services/CommandModeService.swift` | 6 | #1409 images. Pichi's operation wrapper, verified model admission, output validity check |
| `Sources/Fluid/UI/MeetingTranscriptionView.swift` | 4 | Calendar choose and decline behind the projection check, with `expectedOwnership` |
| `Sources/Fluid/ContentView.swift` | 4 | Parent's toolbar group and no per-column background. The window background is the palette's `sidebarBackground`, as in the parent since 1.6.14 (section 11) |
| `Sources/Fluid/Analytics/AnalyticsDatabase.swift` | 3 | Parent's `daily_summary` per-day loop. Pichi's `installation_identity` table, `live_meeting_count`, 6-column usage rows |
| `Tests/FluidDictationIntegrationTests/SpeakerTurnMergingTests.swift` | 2 | Pichi's `makeHarness` plus the parent's five calendar parameters |
| `Sources/Fluid/UI/SettingsView.swift` | 2 | Parent's moved Text Formatting block with palette ink. Pichi's dictation context guard |
| `Sources/Fluid/UI/MeetingRecordingPill.swift` | 2 | Parent's audio level (#1457) inside Pichi's microphone branch. Mute indicator and hit testing stay |
| `Sources/Fluid/UI/FeedbackView.swift` | 2 | Parent's `.fluidSwitch()` and scrollbar style. Pichi's `if includeDetails` |
| `Sources/Fluid/UI/ChangelogView.swift` | 2 | Pichi's `ScrollViewReader` around the parent's `FluidScrollView`. `.fluidPageContent()` loses its removed parameters |
| `Sources/Fluid/UI/AppSearchResultsView.swift` | 2 | Pichi's selected-row ink roles |
| `Sources/Fluid/UI/AISettingsView+AIConfiguration.swift` | 2 | Parent's `.fluidSwitch()`. Pichi's prefix cache row and localized state text |
| `Sources/Fluid/Analytics/AnalyticsEvent.swift` | 2 | Parent's `dailySummary`, older summaries removed. Pichi's `nonisolated` and installation events |
| `Tests/run_command_cancellation_tests.sh` | 1 | Source list gains the parent's image and temperature support files |
| `Tests/FluidDictationIntegrationTests/AudioHardwareRecoveryTests.swift` | 1 | #1420 layout with Pichi's lock read of `builtInStartDelay` |
| `Tests/FluidDictationIntegrationTests/AnalyticsDatabaseTests.swift` | 1 | Parent's body with Pichi's anonymous checks (section 7) |
| `Tests/CommandModelCatalogTests.swift` | 1 | Union in the defaults double only. No test body touched |
| `Sources/Fluid/Views/RewriteModeView.swift` | 1 | Pichi's hover colours with the parent's page inset |
| `Sources/Fluid/UI/TranscriptionHistoryView.swift` | 1 | Parent's flat row padding. Selected row keeps Pichi's validated surface |
| `Sources/Fluid/UI/StatsView.swift` | 1 | Parent's card layout with Pichi's brand text and ink |
| `Sources/Fluid/UI/StatsTodayHero.swift` | 1 | Parent's bar height with Pichi's localized label |
| `Sources/Fluid/UI/StatsHighlightsView.swift` | 1 | Parent's spacing with Pichi's localized format |
| `Sources/Fluid/UI/SettingsSearchPresentation.swift` | 1 | Parent removed the persistent scroller types. Pichi's localized hint stays |
| `Sources/Fluid/UI/MeetingRecordingSettingsSheet.swift` | 1 | Pichi's localized subtitles plus the parent's integrations subtitle |
| `Sources/Fluid/UI/MeetingLiveCaptionBubbles.swift` | 1 | Pichi's side |
| `Sources/Fluid/UI/FluidIntelligenceDemoView.swift` | 1 | Pichi's `AppSegmentedPicker` plus the parent's `FluidScrollView` |
| `Sources/Fluid/UI/DashboardView.swift` | 1 | Parent's invitation without its own fill and stroke |
| `Sources/Fluid/UI/AnalyticsPrivacyView.swift` | 1 | Pichi's bullets with the parent's active-use wording |
| `Sources/Fluid/UI/AISettings/DictationScreenContextSettings.swift` | 1 | Pichi's localized label with the parent's `.fluidSwitch()` |
| `Sources/Fluid/Theme/Components/ThemedCard.swift` | 1 | Parent's flattened card |
| `Sources/Fluid/Services/ModelTemperatureSupport.swift` | 1 | Pichi's case-sensitive key body, parent's non-private signature (image support reuses it) |
| `Sources/Fluid/Services/ModelRepository.swift` | 1 | Parent's `imageSupport` argument. Pichi binds both stores for the operation |
| `Sources/Fluid/Services/LLMClient.swift` | 1 | Parent's `responsesContentPart` (image parts). Pichi's rejection helpers unchanged |
| `Sources/Fluid/Services/FluidServe/FluidServeSkillInstaller.swift` | 1 | Parent's `legacyToolName` and `migrateLegacySkills`. Reads go through Pichi's bounded no-follow reader |
| `Sources/Fluid/Services/FluidServe/FluidServeMeetings.swift` | 1 | Parent's #1490 `appPreference` and managed-preference reading. Pichi's guest-token guard in front. One name constant `toolName = "pichivoice"` |
| `Sources/Fluid/Services/FluidServe/FluidServeCommand.swift` | 1 | Pichi's usage wording with every name from the constant |
| `Sources/Fluid/Services/DictionaryAudioLearningService.swift` | 1 | Pichi's rewritten `pruneExpired` with #1420 interval comparisons |
| `Sources/Fluid/Services/AppServices.swift` | 1 | Pichi's frozen-recording validation and `onRecordingStarted` plus the parent's `detectedCallApplication` |
| `Sources/Fluid/Persistence/TranscriptionHistoryStore.swift` | 1 | Pichi's `canAccess` guard with #1420 |
| `Sources/Fluid/Persistence/SettingsStore.swift` | 1 | Four calendar settings placed so the mobile build has them. They are per profile |
| `Sources/Fluid/AppDelegate.swift` | 1 | Pichi's `refreshProviderAPIKeys()` and the parent's #1420 deadline comparison |
| `Info.plist` | 1 | Pichi accessibility text plus the parent's calendar usage description, rewritten with `$(PICHI_PRODUCT_NAME)` and a statement of where a calendar name can go |

### With the combined alignment branch (`92766f1aa`)

`7d5970185` joins PRs 246, 256 and 257 with `main` `1d508fd5e` and two fixes. Seven files conflicted:

| File | Resolution |
| --- | --- |
| `.gitignore` | One Python bytecode section covers the lines both sides added |
| `Fluid.xcodeproj/project.pbxproj` | The mobile source lists are generated again from the merged `Sources/Mobile/shared-sources.txt`. The union driver had kept two lines twice |
| `Sources/Fluid/Services/CommandModeService.swift` | The tool loop keeps both checks: `if (SettingsStore.shared.commandModeConfirmBeforeExecute && Self.requiresConfirmation(tc.command, workingDirectory: tc.workingDirectory)) \|\| self.awaitsImageConsent(for: tc.imagePath) {` |
| `Sources/Fluid/Services/Meeting/MeetingSessionCoordinator.swift` | Every pipeline save goes through one helper, `savePipelineCopy`. It carries a title edited during processing and live notes, and saves again while either is newer. The start path keeps `saveCarryingLiveNotes`. Notes of other meetings stay editable while one is processed |
| `Sources/Fluid/UI/MeetingSessionCanvases.swift` | The parent's notes tab, header and speaker strip with the paged transcript, and a rename that follows the shown meeting's availability |
| `Sources/Fluid/UI/MeetingTranscriptionView.swift` | The parent's pages. Rename, change and audio deletion ask the coordinator about each meeting |
| `Tests/run_command_cancellation_tests.sh` | The source list keeps `CommandModeSecretReads.swift` and every file this branch added |

Four places had no conflict and still needed work:

- The parent moved the meeting list to `MeetingHomeList.swift`, so the availability of each row moved there. Otherwise a meeting being processed would lock every row again.
- A transcript page is bounded, so it is laid out whole in a `VStack`. The parent's lazy stack only estimates its height.
- Result canvases need a notes model, which the tests from the alignment branch now pass.
- The `ui_contrast` probe requires the palette surface behind the sidebar, not the translucent material of #1439 (section 11).

`SECURITY.md` describes the secret-read check under Known limits, and `docs/development/upstream.md` lists it among the deliberate Pichi extensions.

## 5. Parent changes and Pichi behaviour

### Accepted, and they change Pichi behaviour

| Parent change | Effect in Pichi |
| --- | --- |
| #1346 Hummingbird Local API | A client disconnect no longer cancels its route. `stop()` gives routes 1 s before cancelling. Malformed HTTP gets NIO's bare 400. 404 and 405 are not behind the profile gate. 21 new packages, all Apache-2.0 per the GitHub license API (the bundled BoringSSL licence in swift-nio-ssl is not checked) |
| #1356, #1358 summaries | Template summaries show with an "outdated" mark after the transcript changes. Prompt edits no longer hide custom summaries. A template summary job survives navigation. CLI prints "Outdated:" |
| #1407 on-device summaries | An on-device summary no longer holds the audio lease, so dictation works during it. Cleanup through local endpoints and cloud providers now also runs during a summary |
| #1406 | RAM-scaled limit on the eager `materialize` only. Pichi's bounded replay stays |
| #1382 | `@concurrent` on `TerminalService.execute` (main actor no longer waits) |
| #1324, #1325 | Speaker labels for video files. File transcripts in settings backups |
| #1366, #689, #1375 | Long Pro dictation, mouse and function key shortcuts, per-shortcut style and Auto-send. The Smart dictation row is gone (now a style) |
| #1368, #1457 | Draggable, dismissible pill. Bars show the loudest recent source. Pichi's "paused microphone shows 0" guard is dropped (it was unreachable) |
| #1365, #1380, #1383, #1421 | Meeting home page replaces the history sidebar. Cached pages. Centered changelog. Sidebar fixed at 264 pt with a 56 pt rail (was resizable 264 to 360) |
| #1425 | File transcription becomes a home list plus full-page transcript. The resizable split pane is gone. "Clear all" is "Delete all" |
| #1396 | Dictionary home list and add-word page replace the drawer |
| #1405, #1411, #1432 | Paragraph Edit button. Dashboard recent meetings. Meeting notes, saved on quit, in Markdown and JSON exports and in the Local API and CLI |
| #1444, #1452, #1480 | Apple Calendar naming and invitee speaker names. Pinned speakers and audio samples. Helium browser |
| #1409 | Command Mode can see the screen and attached images |
| #1459 | One `daily_summary` analytics event replaces four. `model_download_started` is dropped |
| #1437, #1490, #1420 | CLI rename. Meeting access ignores argv (the parent's reading is kept as stricter). Date comparisons that crash on early macOS 27.2 betas |
| #1439 | Window and sidebar refresh, with the chrome of the parent's 1.6.14 (section 11). Settings uses the parent's `FluidScrollView` |
| #1363 | Merged, but inert in Pichi by the owner's decision (section 3) |

### Not taken, or only partly taken

| Parent change | Reason |
| --- | --- |
| `TerminalService` rewrite and its `PipeCollector` (#1382) | Pichi's `TerminalCommandExecution` drains pipes, ends the process group and is cancellable |
| `LLMClient` hunks of #1382 | Pichi already holds #1382 plus the native Ollama path |
| #1363 stop-and-transcribe when the meeting app quits | Owner: record until Stop. Pichi's recovery loop retries without limit, so `.sourceApplicationEnded` never fires. The parent's coordinator handling stays and its tests emit the event directly |
| Hardware-aware model recommendation (A2) | Returns nothing for S1-mini and drops Intel. GigaAM stays featured for Russian |
| Parent overlay-hide condition (A2) | Pichi's `hidesOverlayOnStop` already covers it |
| Parent `Color.primary` row tints (#1439, #1421) | Contrast on Pichi palettes drops below 4.5:1 (measured 3.74 to 4.18). Row surfaces use theme roles instead |
| `ScrollView` to `FluidScrollView` in the macOS caption viewport (#1444) | Pichi's viewport lives in a file outside the lane. Follow-up |
| Row "Rename %@..." for speakers (#1444) | Pichi's Rename Speaker path has ownership checks |
| Parent presentation `@State`, `TranscriptionDocument(result:)`, raw colors, `.task(id:)` in file transcription | Pichi's projection state, immutable profile-fenced document and theme roles stay |
| Parent's CLI helper bundle id `com.FluidApp.fluidvoice`, `text(at:)` installer reader | Pichi derives identity from the enclosing app and reads skills through its bounded reader |
| Parent README sections (cask, sponsors, What's New, model guidance, build and analytics text) | FluidVoice specific or already covered by Pichi's README |
| Parent's `SettingsPersistentScroller` handling (Pichi extension) | Gone with the parent's switch to `FluidScrollView` |
| `.github/workflows/pr-archive.yml` | Parent text kept. The job runs only on `altic-dev/FluidVoice` |

## 6. Pichi extensions added or kept on top of the parent

- Private-profile admission and concealment on every new surface: Local API router gate (503), summaries, meeting home actions, file transcription actions, notes, calendar chip and invitee line, cached pages (`PichiPageRoot` disables and hides them while concealed, no prewarm while concealed or closing).
- Notes: `updateNotes(expectedOwnership:)`, notes keyed by meeting ID plus owner, `PrivateProfileTransitionSaving` (notes saved after private views hide and before admission closes). Protected portable export carries no notes.
- Calendar: choose and decline check the meeting's owner. Settings are per profile. The usage description says where a calendar-derived name can go (cloud publication, cloud AI summaries, Local API, CLI, exports, local backups).
- `PICHI_MEETING_MODELS_STANDALONE` compile flag: `MeetingCallLinkReader` is left out under it. The CLI helper target and the portable probes define it and compile `MeetingCalendarModels.swift` and `MeetingCallLink.swift`. The mobile app compiles the five calendar files (275 files in the shared sources list).
- CLI: one `toolName` constant (`pichivoice`), an `fv-serve` symlink created by a build phase, skill migration that rewrites only skills this installation owns and also finds a skill saved under the old skill name `fluidmeet` (`main` 0.5.3 names it `pichimeet`), helper bundle id unchanged (`$(PICHI_BUNDLE_IDENTIFIER).fv-serve`). Bounded no-follow skill reads stay.
- Command Mode: image-support cache bound to the profile (it was in guest defaults). Chat screenshots deleted at a profile transition. The screen prompt uses the app display name.
- Image support and screenshots per profile are new tests (section 7).
- Summaries: prompt-version check in `isShown`, citation check for grounded summaries, encrypted meetings in memory only, `summaryInProgress` error, a Pichi overload `withSummary(activity:)` for the grounded summary (still holds the audio lease).
- Analytics: anonymous events only (`$process_person_profile` false, no `$set`), model name cleaning, consent rules, `live_meeting_count` carried into `daily_summary`.
- Window: palette stroke on the content panel, accent selected row in the sidebar.
- Dictionary: the rows are the parent's. `DictionaryHomeList+Pichi.swift` adds record pronunciation and saved recordings to a word's context menu and the privacy note below the words. A word is tested on its own page, as in the parent.
- Meeting rows: display title, saved location line, readable speakers, localized text, profile-scoped title editor id. Helium added to the registry browsers.
- Localization: Russian entries for every new string (148 new catalog keys, 4175 to 4323: five from the review fixes and twelve from the Command Mode capture folder and consent, `1a06f592d` and `edc727fca`; plus `NSCalendarsFullAccessUsageDescription`). Terms used: speaker = участник, segment = реплика, transcript = расшифровка, summary = итоги. "Experimental" now reads «Эксперименты» (the longer text did not fit the sidebar row).
- Cached pages follow accent hex and brand revision (`AppPageInputs`).
- Docs: `upstream.md` partial-port rows (#1382, #1407, #1406, #1420) and the Hummingbird rows settled. `recording-reliability.md` row for the meeting app quitting. `analytics.md` updated. README and README.ru.md CLI section.

## 7. Tests

### Parent tests adapted

Rows are in the test exception table of `docs/development/upstream.md`. On 2026-12-12 an independent reviewer found seven of the nine rows minimal. The other two, `MeetingRecoveryTests` and `FluidServeTests`, were reduced to minimal adaptations and passed a second review, together with a new row for seven `private` keywords removed in `MeetingRecoveryTests.swift` (used by a new Pichi test of a failed metadata save during start) and a row for `FluidServeTests` differences that predate this sync. All of them are approved under the owner's delegation. A row for the shimmer tests in `OverlayCaptionPresentationTests`, also older than this sync, stays pending until step 3, where the parent changes the same tests.

| Test file | Change |
| --- | --- |
| `TerminalServiceTests.swift` | `testBackgroundedChildDoesNotHoldResult` uses a 1 s timeout instead of 10 s. Pichi's process-group execution holds the result until the group ends |
| `MeetingRecoveryTests.swift` | `testNotesTypedDuringAFailedStartSurviveOnTheRecoverableOffer` keeps 25 of the parent's 27 lines and all six checks. Only the fault differs: `capture.onStart` cancels the start, because Pichi keeps capturing when the recording-state save fails. Pichi's own path is tested by `testNotesAndAudioSurviveAFailedMetadataSaveWhileRecordingContinues` in `Features/Meeting/MeetingRecoveryTests+PichiStartMetadataSave.swift`: the body this test had at `ca4314521`, plus checks of `metadataPersistenceDelayed`, the continuing recording and the saved audio. For it seven parent declarations lose only `private` (a second row) |
| `ModelImageSupportTests.swift` | `testStore_keepsEndpointsSeparate` reads the model back as `llava`. Pichi keeps model IDs case-sensitive |
| `AnalyticsDatabaseTests.swift` | `testActivityUsageModelsAndLatencyShareOneDailySummary` checks anonymous events and `openai/custom_model` |
| `FluidServeTests.swift` | The parent's #1437 and #1490 tests keep the parent's `fluidvoice` paths and exit status checks. Only `testTheBundledCommandReallyRunsAndObeysTheSwitch` uses `pichivoice`, for the real bundled helper: it runs its copy inside Pichi's isolated fixture app and recreates the `fv-serve` alias beside the copy. `runProcess` keeps Pichi's file-backed output with a 10 s bound. A second row lists differences that predate this sync: the reader's expected line, the file check after skill removal, the skill marker, English agent labels, the app name arguments and the fixture setup outside the test bodies |
| `FileTranscriptRenameTests.swift` | `testSpeakerNaming` creates its store with Pichi's `InMemoryFileHistoryDefaults()` instead of the parent's `UserDefaults()` stub, which Pichi replaced before this sync |
| `CustomDictionaryManualEntryTests.swift` | `testExactCaseOverrideDoesNotDisableBuiltInCorrectionsForOtherCases` (parent 0ef907f33) uses the product spelling from `AppBrand`. Pichi's built-in dictionary corrects the brand's name, not `fluid voice` (a04a7ac5e adapted `DictationE2ETests` the same way) |
| `OverlayCaptionPresentationTests.swift` | `testAutoSendIndicatorFitsEveryBottomOverlayWithoutResizing` (parent #1375) binds its own `MenuBarManager` to the host ASR. Pichi mounts `ContentView`, which makes that binding, only after account restoration, which the test host never completes. The row also covers the same pre-sync edit of the sibling test (2f1ac1b6d) |
| `CommandCancellationTests.swift` (probe) | `main()` calls the two new image retry checks, kept in the Pichi companion file `CommandCancellationTests+PichiImageRetry.swift`, as it already calls the Pichi confirmation checks (56a14c7d3, before this sync; the row covers both) |

Other parent test files touched without a body change worth a row: `MeetingRecoveryTests.swift` (new `notes` argument), `CommandModelCatalogTests.swift` (defaults double only), `SpeakerTurnMergingTests.swift` (harness helper).

### New Pichi tests

| Area | Tests |
| --- | --- |
| Meetings | `MeetingHomeListPichiTests`, `MeetingRecordingPillMuteControlTests`, `MeetingCaptureRelaunchRecoveryPichiTests` (includes the #1363 decision), `MeetingSummaryGenerationPichiTests`, `MeetingOnDeviceSummaryPichiTests`, `MeetingNotesOwnershipPichiTests`, `MeetingNotesPichiTests`, `MeetingCalendarOwnershipPichiTests`, a failed metadata save at start in `MeetingRecoveryTests+PichiStartMetadataSave.swift`, a browser registry test in `MeetingAutoDetectorCallEvidenceTests`, notes cases in the export and lifecycle tests |
| File transcription | `FileTranscriptLibraryTests` |
| Navigation and settings | `PichiOnboardingSelectionTests`, `PichiCachedPageTests`, `PichiBackupImportWarningTests`, `PichiAISettingsReloadTests`, `PichiMainSidebarRowTests`, `PichiDictionaryHomeRowTests`, three cases in `ChangelogNoteTests` |
| Command Mode | `CommandImageSupportProfileTests`, `CommandScreenshotProfileTransitionTests` |
| CLI | Skill migration and alias cases in the containment and grounded-summary harnesses, signed build product path tests |
| Review fixes (`6054a5a3d`) | `MeetingBrandTextTests`, `CloudImageRejectionTests`, `CommandImageTextLocalizationTests`, `MeetingDeferredStopNotesTests`, `MeetingNotesEditorTextTests`, new cases in `OllamaChatTransportTests` and `MeetingHomeListPichiTests`. `c234bc81a`: both image retry clauses in the `command_cancellation` probe (22 checks; removing either clause or the no-image guard fails it) |
| Coverage of the new code (`a51bd78c8`, `79011a753`, `dc19d0721`) | Services: `PrivateProfileSavingTransitionTests`, `DictationHistoryAdmissionPichiTests`, `MeetingSyncServicesPichiTests`, `MeetingCallLinkDefaultReaderPichiTests`, `FluidServeSummaryNotesPichiTests`, `OllamaNativeImageContentPichiTests`, `CommandImageRejectionRetryPichiTests`, `UpdateStagedBundleValidationPichiTests`. App pages: `PichiFileTranscriptionPageTests`, `PichiChangelogPageTests`, `PichiDictionaryPageTests`, `PichiHistoryPageTests`, `PichiDashboardMeetingsTests`, `PichiMeetingNotesTransitionTests`, `PichiMainWindowPanelTests`, `PichiCommandModePageTests`, `PichiSettingsPageTests`. Meetings: `PichiMeetingCalendarUITests`, `PichiMeetingHomeListUITests`, `PichiMeetingCanvasUITests`, `PichiMeetingSummaryUITests`, `PichiMeetingPageUITests` with `PichiMeetingUIHarness`, which hosts a view in an off-screen window and reaches SwiftUI with synthetic clicks, shortcuts and menu choices |
| Merge with `main` 0.5.3 (`7b5d25dbf`) | `FluidServeSkillMigrationPichiTests`: a skill saved under the old skill name that calls the old command is migrated, and one that belongs to another copy of the app is left alone. `testFailedRemoteSummaryLogsRouteModelAndErrorCode` (a Pichi test from `main`) builds the app-wide summary job. `fe8859c5f`: `MeetingSummaryGenerationPichiTests` checks that a failed on-device summary is logged with its route and reported |
| Merge with the combined alignment branch (`92766f1aa`, `8769a6eb6`) | `PichiMeetingHomeListUITests`: row actions follow each meeting's availability, not the page's. `NativeSidebarContrastTests` in the `ui_contrast` probe: row titles and icons of the shipped and example brands keep their contrast on the opaque window grey |
| Hosted SwiftUI views on macOS 26 (`93c5e765d`) | `PichiHostedAccessibility` sets `AXEnhancedUserInterface` on the test application, as an assistive app does, and clears it after the test. macOS 26 builds the accessibility objects of a hosted SwiftUI view only then; macOS 27, which CI runs, always does. `testHostedResultLaysOutOneBoundedPageOfLongTranscript` and `testShippedCardButtonsLeadToTheirFeatureWhenEligible`, both from the alignment branch, use it |
| Notes typed during the final save (`a30d1c38d`) | `testNotesTypedDuringTheFinalSaveSurviveARefusedWrite` in `MeetingRecoveryTests+PichiStartMetadataSave.swift`: when the write that adds the notes is refused, the pipeline fails, its failure save carries the notes, the audio stays, and a retry completes the meeting with them |
| Summary type fix (`4a55f26af`) | `PichiMeetingSummaryUITests`: showing a running job's type keeps the saved type until the user picks one |

Many of the XCTest files above were first checked only for syntax or in scratch builds. Which of them ran is in section 8.

After the manual CI run, twelve more Pichi test files under `Tests/FluidDictationIntegrationTests/Features/` (`69dc66186` to `56118324e`, about 640 lines) run changed lines that no test reached: the speech service's profile reconcile and idle model residency, the onboarding backdrop, the meeting coordinator and Command Mode across a profile switch, the feedback page, the provider verification store, the rollback picker's release names, idle model retirement, compound names in dictionary corrections, the dictation audio save retry and the correction archive's profile scope. The six classes that failed on the runner give the coordinator doubles their own English speech settings and read SwiftUI text drawn without a text field on macOS 27 (`PichiMeetingUIHarness.swift`). Such text counts as read-only since `c00374c19`: its selection mode reads editable on read-only text too.

## 8. Checks run

Each result is bound to its revision. Lane harness runs during resolution used working trees, not the final head. They are not repeated here as results for `181717d7a`.

| Revision | Check | Result |
| --- | --- | --- |
| `4bd47db91` (A1) | App build | Passed (`A1-build.log`). Tests not compiled |
| `65be7b5dd` (A2) | App build and build-for-testing | Passed. Tests not run |
| `ef7b06a1a` | App and tests compile | Passed after one local amendment |
| `62ee0adda` (B) | App and tests compile | Passed. SwiftFormat 0.61.1 replay reproduces all 231 parent files |
| `8cf86aefe` | L0 | Passed (`B-L0-2.log`) |
| `4bf7ed3b1` (C1) | build-for-testing | TEST BUILD SUCCEEDED |
| `4bf7ed3b1` (C1) | L0 | Passed, receipt `.build/verify/20261212T023757Z-4bf7ed3b-3016` |
| `4bf7ed3b1` (C1) | Targeted XCTest, 48 classes, test worktree outside Documents | 917 run, 908 passed, 8 opt-in skips, 1 failure: the parent's #1432 notes test (adapted then with the body that `MeetingRecoveryTests+PichiStartMetadataSave.swift` now keeps, section 7; that body passed, `C1-notes-test-adapted.log`) |
| `181717d7a` tree (C2), before the commit | build-for-testing | TEST BUILD SUCCEEDED |
| `181717d7a` tree (C2), before the commit | Quick checks | Localization (both catalogs), build settings, mobile project, plutil, build identity, signed build product (both scripts) and test policy passed. No parent test was lost (script check) |
| Working trees during C2 lanes | Portable harnesses | The lanes ran the harnesses for Command Mode, CLI, meetings, analytics, UI contrast, settings viewport and page presentation. They passed in the lane notes after the lane fixes. These are not final-head results |
| `181717d7a` | L2, test worktree outside Documents | Failed in 1845 s. Check, lint, real-model XCTest, iOS, the six vendored packages and the skip policy passed. XCTest had 3 failures and the probes 9 of 127 (below). Receipt `.build/verify/20261212T035228Z-181717d7-60403` in the test worktree, copied to `.build/upstream-sync-20261210/evidence/L2-181717d7/` |
| `181717d7a` with the test changes of `1111e05ef`, clean copy | Targeted rerun | XCTest: 22 tests, 0 failures (the whole `OverlayCaptionPresentationTests` class and the changelog and dictionary tests). Probes: 127, 126 passed, 1 skipped, 0 failed |
| `6054a5a3d` tree, before the commit | build-for-testing | TEST BUILD SUCCEEDED |
| `6054a5a3d` tree, before the commit | Quick checks | Changed-line SwiftLint 0 blocking findings, localization (4311 keys, complete English and Russian), test policy and mobile project passed. Probes touched by the fixes passed alone: command model catalog, command cancellation, command UI localization, command session boundary, meeting capture PCM |
| `6054a5a3d` (clean) | L2, test worktree outside Documents | **Passed** in 2098 s: check, lint, XCTest (1126 s), probes, real-model XCTest, iOS (611 s), the six vendored packages and the skip policy. One probe, `meeting_privacy_context`, failed beside other work and passed alone on the gate's retry, so the gate names it flaky (cause below). Receipt `.build/verify/20261212T051846Z-6054a5a3-7946` in the test worktree, copied to `.build/upstream-sync-20261210/evidence/L2-6054a5a3/` |
| `c234bc81a` (clean) | L1 with coverage, base `origin/main` | **Passed** in 1127 s: check, lint, XCTest (4544 tests, 86 skipped, 0 failures; L1 leaves the two soak tests to L2, and they passed at `6054a5a3d`), all probes with no flaky one, real-model XCTest, iOS, `PichiGigaAM` and the skip policy. `c234bc81a` changes only a probe and the exception table, so the rest of the `6054a5a3d` result stands. Receipt `.build/verify/20261212T055431Z-c234bc81-43510`, copied to `.build/upstream-sync-20261210/evidence/L1-coverage-c234bc81/` |
| `c234bc81a` | Changed-line coverage (information, no threshold) | Since `origin/main` (merge base `03a62b9a1`, includes the refactor PRs 245 and 246): 2801 of 4850 changed executable lines run, 57.8 percent, and 19473 merged-history lines are not gated. Since the refactor head `c5d8f8c92` (this sync alone, `changed-line-coverage.py --base c5d8f8c92` on the same XCTest result): 2751 of 4793, 57.4 percent, and 10594 merged-history lines are not gated. Both outputs are in the evidence folder |
| `a77d20db2` | Where the lines the coverage gate counts come from (`gated_by_commit.py` in the evidence folder: non-blank, non-comment lines in `Sources/`, `git blame c5d8f8c92..HEAD`, the gate's own rule for gated lines) | 5364 lines. 4179 (77.9 percent) come from merge B: Pichi code in the parent's files reformatted by SwiftFormat 0.61.1, as in the parent's #1385, formatting only. 1102 (20.5 percent) come from the conflict resolutions in A1 (101), A2 (355), C1 (453) and C2 (193). 83 (1.5 percent) come from the review fixes in `6054a5a3d`. The gate counts only executable lines (4793), so the shares are approximate |
| `55445ad88`, `302fa7e10` (main `ac1649a68` merged) | L0 | Passed |
| `765d32475` (test row lane) | `MeetingRecoveryTests` (the two changed tests) and the whole `FluidServeTests` class; L0 | 46 of 46 passed; L0 passed |
| `373f168fe` | The new Pichi test of a failed metadata save during start; L0 | 1 of 1 passed; L0 passed |
| `67765ef46` (PR 246 head `290d6835f` merged) | L0 | Passed |
| `2d9cac3c7` and `58a7abf8c` (Command Mode consent lane) | XCTest of the consent, capture folder and flow classes with their neighbours; probes `command_cancellation`, `command_model_catalog`, `command_ui_localization`, `command_session_boundary` and five probes that compile the changed files; a negative control; L0 | 43 of 43 and then 24 of 24 passed; 9 probes passed; with the consent hook and the backstop removed exactly the two expected flow tests failed; L0 passed |
| `7a8489995` (consent merged) | L0 | Passed |
| `b62a14339` (restore lane) | Build for testing and the 21 tests that read touched files as text; all probes; mobile project check; L0 | Passed; probes 126 passed, 1 opt-in skip |
| `c891ca1d4` (restore merged) | Restore tool again, bases `290d6835f` and `c5d8f8c92` | Nothing left to restore |
| `b9cbb2a72` | L0 | Passed |
| `b9cbb2a72` (clean), test worktree outside Documents | L1 with coverage, base `290d6835f` | **Passed** in 1578 s: check, lint, XCTest (784 s, no failures), probes (457 s), real-model XCTest, iOS (341 s), skip policy |
| `b9cbb2a72` | Changed-line coverage (information, no threshold; a copy of the script that lists every line) | Since `290d6835f`: 1059 of 2010 changed executable lines run (52.7 percent), 951 do not. By origin: 490 formatting only (343 merge B lines where SwiftFormat changed tokens, such as an added `self.` or `Sendable`; 147 Pichi lines re-laid out in conflict resolutions), 161 parent logic, 300 new code (274 of them in SwiftUI views). Before the restore, at `c234bc81a` since `c5d8f8c92`: 2751 of 4793 (57.4 percent), 2042 not run. The restore took about 2800 gated lines out, mostly run ones, so the share fell while the lines not run halved. It also shrank the difference from the parent in the 93 files from 26930 to 24847 added lines |
| `96eb35757` (services tests), worktree outside Documents | The 8 new classes with coverage; L0 | 16 of 16 passed; 18 of the 23 new service lines run. L0 passed |
| `6db02cbf6` (app page tests), worktree outside Documents | The 9 new classes together; L0 | 20 of 20 passed; 71 of the 114 new page lines run. L0 passed |
| `9a6efa16f` (meeting interface tests), worktree outside Documents | The 5 new classes with coverage; L0 | 19 of 19 passed; 160 of the 163 new meeting interface lines run. L0 passed |
| `4a55f26af` (summary type fix), worktree outside Documents | `PichiMeetingSummaryUITests`; the same with the saving `didSet` put back; `meeting_summary_ui_parity.py`; L0 | 4 of 4 passed. With the old `didSet` exactly the new checks fail, in both appearances. Parity: 42 checks passed. L0 passed |
| `f205ab9fe`, worktree outside Documents | L2 with coverage, base `290d6835f` | **Failed** in XCTest only: 4627 tests, 86 skipped, 3 failures in two new tests of `PichiFileTranscriptionPageTests` (the library showed one of two rows; the speakers sheet did not open after the name click). Every other step passed: check (150 s), lint, probes (126 of 127, one skipped by policy), real-model XCTest (55), iOS (464, 47 skipped), six `Vendor` packages, skip policy |
| `f205ab9fe` | Changed-line coverage (information, no threshold; the listing script) | 1557 of 2016 (77.2 percent). Uncovered 459: 322 formatting only, 83 parent logic, 54 new code |
| `f205ab9fe` | `PichiFileTranscriptionPageTests` alone | The reveal test failed at another step: Return reached the speakers sheet before Save was enabled. The search test passed |
| `419217139` (waits in those tests: conditions up to 10 s, a steady row count, the sheet's initial focus, key presses repeated until the sheet closes; product code unchanged) | The class five times: three runs at load about 6, two with 32 busy processes on the 16 cores (load up to 210) | 4 of 4 in every run. This fixed the race seen alone, not the full-run failure |
| `970e70cb0`, worktree outside Documents | L2 XCTest part with coverage, base `290d6835f` | **Failed**: 4627 tests, 86 skipped, the same 3 failures. Ruled out: load (the class passes alone at load 210), app activation and hiding, display sleep |
| `970e70cb0` | Bisection over the 274 classes that run before the file page class (eight subset runs) | `PichiCachedPageTests` followed by the file page class gives the same 3 failures; each passes alone. XCTest builds every test case before the run, and the file page tests kept `FileTranscriptionHistoryStore.shared` from that moment. The cached page tests switch profiles through `PrivateProfileService` with an empty prepare step, so the transition empties `PrivateProfileObjectCache` without retiring the stores, and the page resolved a second store of the same profile. The app's transition retires the old stores first (`PrivateProfileService.swift:118`) |
| `439f3b8bd` (the file page tests resolve the store on each use) | `PichiCachedPageTests`, then `PichiFileTranscriptionPageTests` | 8 of 8 passed |
| `439f3b8bd`, worktree outside Documents | L2 XCTest part with coverage, base `290d6835f` | **Passed** in 1421 s: 4627 tests, 86 skipped, 0 failures. Receipt `.build/verify/20261212T144013Z-439f3b8b-26356/receipt.json` in the test worktree, copied to `.build/upstream-sync-20261210/evidence/L2-xctest-coverage-439f3b8b/` |
| `439f3b8bd` | Changed-line coverage (information, no threshold; the listing script) | 1562 of 2016 (77.5 percent). Uncovered 454: 320 formatting only, 81 parent logic, 53 new code. Covering every new-code line would give 1615 of 2016 (80.1 percent) |
| `439f3b8bd` | All changed lines since `290d6835f`, the parent's code included (`changed-line-coverage.py --diff-file`, a diff with `--unified=0`) | 7263 of 10336 (70.3 percent) |
| `439f3b8bd` | L0 | Passed |
| `3533f705a` | Manual CI run 48990880602 (pichi-ci: macOS L1 XCTest and probes, iOS) | **Failed** in the macOS XCTest job only: 4625 tests, 110 skipped, 8 tests failed in six classes new in this sync; every other job passed |
| lane of `d6cec74a0` | The five failing recording tests and the file page class, with the host's speech model pinned to GigaAM as on the runner | Before the fix 12 failures in exactly the five CI tests; after it 17 of 17 passed, and 17 of 17 without the pin |
| `b20649974` | L2 XCTest part with coverage | Did not build: a new test called the harness factory, which the runner fix made throwing, without `try`; fixed in `96c493453` |
| `96c493453`, worktree outside Documents | L2 XCTest part with coverage, base `290d6835f` | **Passed** in about 1530 s: 4655 tests, 86 skipped, 0 failures |
| `96c493453` | Changed-line coverage (the gate's measure) | 1641 of 2016 (81.4 percent), 375 uncovered: 253 formatting only, 69 parent logic, 53 new Pichi code. All changed lines, the parent's code included: 7358 of 10336 (71.2 percent) |
| `bcce95079` | Manual CI run 49763349203 (pichi-ci: macOS L1 XCTest and probes, iOS) | **Failed** in the macOS XCTest job only: 4653 tests, 110 skipped, 3 tests failed (5 failures), the three macOS 27 UI tests; the five recording tests and every other job passed. The failure dumps show each paragraph read through its selection manager, marked editable |
| `c00374c19` | The eight classes that use the meeting UI harness, macOS 26 | 29 of 29 passed. Before macOS 27 the lookups read fields as before, so only the runner checks the fix |
| `fc540a395` | Manual CI run 49796635719 (pichi-ci: macOS L1 XCTest and probes, iOS) | **Passed** every job; the XCTest step took 1248 s on the macOS 27 runner, so the drawn-text fix holds there |
| `ee907ba3a` (PR 246 head `7e654ea13` merged, with `main` `99418c7ea`) | L0 | Passed in 130 s |
| `ee907ba3a` | The dictionary classes and the XCTest classes the base added or changed (11 classes) and the file page class, macOS 26 | 133 of 133 passed; the build compiles the merge |
| `ee907ba3a` | Trial merges with the open pull requests, as GitHub merges them (no union driver for `project.pbxproj`) | #241: 5 files; #248: `MeetingSessionCanvases.swift`; #256 and #257: `project.pbxproj`, `CommandModeService.swift`, `Tests/run_command_cancellation_tests.sh`; #259: 10 files; #261 and #263: 3 files each; #262: 13 files |
| `752c118e3`, worktree outside Documents | L2 XCTest part with coverage, base `7e654ea13` | **Passed** in 1418 s: 4702 tests, 86 skipped, 0 failures |
| `752c118e3` | Changed-line coverage (the gate's measure, base `7e654ea13`) | 1642 of 2010 (81.7 percent), 368 uncovered: 248 formatting only, 67 parent logic, 53 new Pichi code. The 6 lines of `ScreenCaptureMeetingRuntime` in `MeetingCaptureEngine.swift` are on PR 249's hardware-bound list and not gated. All changed lines, the parent's code included: 7358 of 10317 (71.3 percent) |
| `752c118e3` | Manual CI run 49817939339 (pichi-ci: macOS L1 XCTest and probes, iOS) | **Passed** every job |
| `7b5d25dbf` (PR 246 head `49556f7ce` merged, with `main` 0.5.3) | XCTest classes of the code both sides changed (39 classes) and the file page class, macOS 26 | **Passed**: 892 tests, 8 skipped (opt-in hardware and live tests), 0 failures; the build compiles the merge |
| `7b5d25dbf` | L0 | **Passed** in 149 s |
| `7b5d25dbf` | Portable probes whose source lists or checks touch a file of this merge | 22 of 22 passed: `private_profile_activation_summary`, `private_panel_concealment`, `meeting_picker`, `analytics_private_profile`, `analytics_config`, `fluid_serve`, `command_cancellation`, `command_model_catalog`, `meeting_end_countdown`, `meeting_capture_pcm`, `private_capture_feedback`, `meeting_backup_refresh`, `meeting_computer_audio`, `settings_owned_copy`, `settings_backup_concurrency`, `history_private_projection`, `meeting_timeline_trace`, `voice_edit_cancellation`, `dictation_context_profile`, `meeting_session_store_checkpoint`, `publication_composition`, `brand_profile` |
| `7b5d25dbf`, worktree outside Documents | L2 XCTest part with coverage, base `49556f7ce` | **Passed** in 1587 s: 4788 tests, 86 skipped, 0 failures |
| `7b5d25dbf` | Changed-line coverage (the gate's measure, base `49556f7ce`) | 1673 of 2046 (81.8 percent), 373 uncovered: 249 formatting only, 69 parent logic, 55 new Pichi code (two of them from this merge: the toolbar's feedback action in `ContentView.swift` and the on-device summary entry, which `fe8859c5f` now tests). The 6 hardware-bound capture lines are not gated. All changed lines, the parent's code included: 7382 of 10343 (71.4 percent) |
| `7b5d25dbf` | Trial merges with `main` `1d508fd5e` and the open pull requests, as GitHub merges them | `main` `1d508fd5e` (PRs 248, 267 and 268 are not in PR 246 yet): `.gitignore`, `MeetingSessionCanvases.swift`; #256 and #257: `project.pbxproj`, `CommandModeService.swift`, `Tests/run_command_cancellation_tests.sh` (resolution in section 4); #269: `.gitignore`, `ContentView.swift`, `AppServices.swift`, `MeetingSessionCanvases.swift`, `docs/development/analytics.md` |
| `78ffa1d38` | Manual CI run 50922918621 (pichi-ci: macOS L1 XCTest and probes, iOS) | **Passed** every job |
| `92766f1aa` | Comparison with both sides: lines added or removed by one side and missing from the merge, removed names still in use, changed initializers, protocols and enum cases against new uses | No unexplained difference |
| `92766f1aa` | Syntax of the changed Swift files, String Catalog, iOS project (`update-mobile-project.py --check`, `plutil`) | Passed: no key lost from either side and none without Russian (4344 keys), no missing path or repeated setting |
| `8769a6eb6` | SwiftLint on changed lines, base `7d5970185` | 0 blocking |
| `8769a6eb6` | Text extraction of the 51 probes whose sources this merge changed, with the compiler replaced by a stand-in | All reach their first compile and every listed source exists. Nothing was compiled |
| `2cd76554b` (`8769a6eb6` and this report), worktree outside Documents | App and test build, macOS 26 | TEST BUILD SUCCEEDED |
| `2cd76554b` | 18 XCTest classes whose tests or main subject the combined alignment branch added or changed, and the file page class | 656 tests, 5 skipped, 2 failed: the two hosted tests that `93c5e765d` fixes. They fail at `7d5970185` on the same Mac too, so the merge did not cause it. The soak test of a 90-minute capture took 717 s beside four other builds (380 to 390 s in earlier runs) |
| `2cd76554b` | The 53 probes whose sources or checks this merge touches | **Passed**: 53 of 53 |
| `93c5e765d` | The 238 other XCTest classes that use code the combined branch changed, the two classes with the fixed tests and the file page class | **Passed**: 3465 tests, 67 skipped, 0 failures |
| `93c5e765d` (clean) | L0 | **Passed** in 352 s |
| `93c5e765d` | iOS app and test build | TEST BUILD SUCCEEDED |
| `93c5e765d` (clean) | The gate's iOS part on a new simulator | **Passed** in 398 s: 490 tests, 48 skipped, 0 failures |
| `a30d1c38d` | The new notes test and its two neighbours, also with `savePipelineCopy` of the release branch, where a refused title no longer fails the pipeline | 3 of 3 passed with both versions. With a version that hides the refused write of the notes too, the new test failed: the notes were not on the disk |

The merge of `7e654ea13` had the two conflicts GitHub reported. In `CustomDictionaryView.swift` the base changed a caption of the Pichi word drawer, which this sync replaced with the parent's dictionary home: the new caption (saved replacements leave words that data cleanup hides alone, and changes made during a recording apply from the next recording) replaces the old privacy note in `DictionaryHomeList+Pichi.swift`, and its Russian text came with the base. In `project.pbxproj` both sides added mobile files, and the union driver kept two versions of the mobile source lists; `scripts/dev/update-mobile-project.py` regenerated them from the merged `Sources/Mobile/shared-sources.txt`, and every other line either side added is kept.

The merge of `49556f7ce` conflicted in 13 files. `main` 0.5.3 added error, crash and meeting reports, the in-app feedback form, detailed analytics on by default, Russian mute detection for Zoom and Webex, and the skill name `pichimeet`. How both sides are kept:

| Place | Resolution |
| --- | --- |
| `MeetingSessionCoordinator.swift` | The calendar dependencies and the failure and activity reporters are separate parameters. Every save that carries live notes also logs and reports its failure (a second `saveCarryingLiveNotes`) |
| `MeetingSummaryController.swift` | Manual summaries run in the parent's app-wide `MeetingSummaryGeneration`, so `main`'s failure log and error report moved there |
| `AnalyticsDatabase.swift`, `docs/development/analytics.md` | After detailed analytics is turned off, daily summaries stay as activity only, and error and crash reports stay |
| `FluidServeSkillInstaller.swift` | The launch migration reads the skill under both names. Otherwise a skill saved before both renames would keep calling the retired command name |
| `ContentView.swift`, `SettingsView.swift` | Feedback opens the in-app form. The issue page button of the rollback alert is gone, as in `main` |
| `Localizable.xcstrings` | Merged key by key. The seven keys `main` removed stay removed |

Two checks had no conflict and would still have failed: the summary failure test (section 7) and the `private_profile_activation_summary` probe, which now accepts the failure log an entry point describes before `start()`.

The flaky probe is an old Pichi test bug, not this sync. `Tests/MeetingPrivacyContextTests.swift:1766` checks that the JSON of the held segments has no `1111` or `4111`, but that JSON also holds random segment and track UUIDs, whose hex digits contain those strings in about 1 run in 100. Its text check on the line before passed. The file is unchanged since 2026-10-21.

What the first L2 found, and why. None of it was a product regression from the merge.

| Failure | Cause | Fix in `1111e05ef` |
| --- | --- | --- |
| 7 probes: `dictation_capture_admission`, `factory_brand_vocabulary`, `fluid_audio_capture_options`, `gigaam_artifact_ownership`, `meeting_streaming_echo`, `paste_key_cache`, `stats_snapshot` | They find declarations by text, and the parent's SwiftFormat pass (#1385) dropped redundant `Sendable` and reordered `final nonisolated` | New markers only. Every check is kept |
| `file_transcript_view`, `stats_snapshot` | Their fixed source lists miss new parent files (`FluidScrollView.swift`, #1439; `HistorySearchRevision.swift`, #1325) | Files added to the lists |
| `settings_backup_concurrency` | The backup document gained the file transcripts field (#1325) | A stand-in type, a fixture and a check that redaction keeps that data |
| `ChangelogNoteTests.testReleaseMetadataFollowsTheInterfaceLanguage` (Pichi, written in A2, never run before) | macOS puts a narrow no-break space before «г.» in Russian dates | The comparison reads it as a plain space |
| `CustomDictionaryManualEntryTests` and `OverlayCaptionPresentationTests` (new parent tests) | Pichi contracts (section 7) | Adapted; approved under the owner's delegation after an independent review |

`scripts/test_stats_snapshot.sh` and `scripts/test_history_presentation.sh` were reported failing before this sync. They are not gate probes and were not run here.

## 9. Independent review

Three read-only reviewers read the remerge diffs of the chunks (A1 and A2, C1, C2) at `181717d7a`. Their reports are in the lead session's shared notes as `upstream-sync-review-<chunk>.md`. The coordinator checked each important finding in the code before fixing it.

| Review | Finding | Severity | Resolution |
| --- | --- | --- | --- |
| A | The Meetings settings button (#1380) and three Dashboard texts (#1411, merged in C1) said "FluidMeet" | Important | Fixed in `6054a5a3d` with `AppBrand.text` |
| A | `MeetingViewPrivateProjection` keeps unused rename and search fields, and its test checks them | Nit | Follow-up (section 12) |
| C1 | Notes typed while Stop drains were lost on the deferred live-transcription branch | Important | Fixed: the branch uses `saveCarryingLiveNotes`. The fix agent found the branch is no longer reached from Stop since 9d29f5b84, so the new test checks the four outcomes Stop can reach |
| C1 | The notes editor placeholder and VoiceOver label were English only | Important | Fixed, two catalog keys with Russian |
| C1 | Dashboard recent meetings showed the stored title and a system-locale duration | Nit | Fixed: display title and the meeting list's duration text |
| C1 | `FileTranscriptionProfileHost` unused fields; the `FileTranscriptRenameTests` exception row was not committed | Nit | Follow-up; the row is committed in `1111e05ef` |
| C2 | Pichi's native Ollama path sent OpenAI content parts, which `/api/chat` rejects, so a vision model was recorded as text-only for good | Important | Fixed: text content plus base64 `images`; remote or malformed images are refused before sending, with a new localized message |
| C2 | GigaChat and Yandex error replies are hidden, so Command Mode never saw an image rejection and resent the screenshot on every turn | Important | Fixed: `LLMClient` recognizes an image rejection (400, 415 or 422) in the raw reply of a request that sent an image and throws `ModelImageRejection`, which carries only that fact. Command Mode records the model as text-only and retries without the image |
| C2 | Command Mode image tooltips, notice, placeholder and file panel message were English only | Important | Fixed: two new catalog keys with Russian, and the tooltips and file panel message now use their existing keys. Text only the model reads stays English |
| C2 | The calendar retry task is not stored or cancelled | Nit | Follow-up (section 12), same as the parent |

The reviewers found these correct: product names elsewhere, Russian for the other new strings, private-profile concealment and admission on the new surfaces, recording and capture recovery, the Local API profile gate and response headers, summaries as the parent does them, calendar settings per profile, Command Mode profile isolation and its retry loop guard, the CLI consent fix (#1490), the `live_meeting_count` analytics field, and that every adapted parent test has its row.

### Review of the later Pichi work

One read-only reviewer that did not write the code read the Command Mode capture folder and consent (`1a06f592d`, `edc727fca`, `58a7abf8c`), the image retry checks (`c234bc81a`) and the summary type fix (`4a55f26af`) at `7b18e85a0`. It found no important issue. An image reaches a provider only when the profile's answer is yes at the moment the request is built. `imagePath` containment holds against `..`, links and a file swapped after the check. Every capture is deleted after its command. The summary fix cannot leave the preference in the non-saving state. Removing either consent check fails a named test (checked by reading). Its notes:

| Finding | Severity | Resolution |
| --- | --- | --- |
| The folder limit stops a bare `imagePath` to another file, but a command that runs can copy any file into the folder first; the consent and the command review are the protection | Nit | The `upstream.md` row says so |
| An image attached while consent was on is sent without the image, and without a notice, when consent is turned off before sending; no test covers it | Nit | Follow-up (section 12) |
| One capture folder serves every chat, and a second instance of the same build can sweep the first one's capture at launch | Nit | Follow-up (section 12), low impact |
| "Run without images" keeps the answer for the profile, so later screenshot requests do not ask again | Nit | Intended: one answer per profile, reversible in the approval menu or an attach alert |
| The link case in `CommandImageCaptures.take` is reached only after a swap | Nit | Kept as a guard |

## 10. Not verified

- The whole gate for the merge with the combined alignment branch (`92766f1aa` to `93c5e765d`): the XCTest classes and probes it does not touch, changed-line coverage, the real-model tests and the `Vendor` packages. It runs once, on the release branch.
- Native UI and visual review in light and dark, and in Russian: sidebar, file transcription menus, dictionary home, calendar chip, pill, window chrome, settings scroller, and the Command Mode image consent card, attachment alert and menu toggle.
- The signed build and a signed install.
- Physical iPhone and iPad. The mobile build and the iOS simulator tests run in the gate and in CI (section 8); no device run is recorded for this sync.
- Real calendar access (the Apple Calendar permission prompt and event matching).
- Real screen capture and image attachment in Command Mode, with a vision model.
- Real analytics upload.
- Real model inference and model downloads.
- Hosted SwiftUI behaviour with no accessibility tree: concealment while a transcript or speaker editor is open, notes visibility of concealed meetings, add-word page close on concealment, live language switch of day headers. These have no XCTest. The test host's SwiftUI tree was empty on macOS 26 until `PichiHostedAccessibility` (section 7), so such tests are possible now.
- Hummingbird against a real client over the network, and the licence text bundled in swift-nio-ssl.

## 11. Open owner decisions

On 2026-12-12 the owner delegated these decisions: «сделай в соответствии с твоими лучшими рекомендациями, посоветуйся с родительской сессией» in this session, and «сделай всё в соответствии с твоими лучшими рекомендациями» in the lead session. The lead session's recommendations are applied in this branch before the pull request leaves draft. A row stays open where a fact only the owner has is needed, or where evidence speaks against the recommendation.

| Decision | Detail |
| --- | --- |
| Approve the adapted parent tests | Done under the delegation after two independent reviews; details in section 7. Only the older shimmer row stays pending until step 3 |
| Command Mode screen and image consent | Closed in this pull request by separate Command Mode commits; the sync is not merged or released without them. One consent per profile before the first screenshot or image goes to a provider, `imagePath` limited to this build's own capture folder, each capture deleted after it is read, leftovers deleted at launch. Native screenshots of the consent card are still due |
| Analytics upload allowlist | Kept: the nested fields are still dropped. The sanitising patch is a separate change; PR #241 is in `main` since 2026-12-18 |
| Settings scroller | Done: the parent's `FluidScrollView` |
| Window chrome | The parent's of 1.6.14 (`abbf49907`, 2026-12-09), taken ahead of step 2: the solid palette `sidebarBackground` behind the sidebar and the title bar, the panel button in the title bar, and a page that never drags the window. `MainWindowChrome.swift` is the parent's file of `882cbcae6` plus Pichi's separator line on the content panel; the button keeps inline string literals, so its label stays localized. Until then `8769a6eb6` had put the translucent system material of #1439 under the sidebar, while the title bar kept Pichi's `toolbarBackground`. Pictures of the real window showed two tones, in the dark theme a grey-green sidebar under a violet-black title bar. All brand packages in the repository give both roles one color. The `ui_contrast` probe checks the row inks on this surface. The parent's `Color.primary` row tints stay out (3.74 to 4.18) |
| Repeated controls and the page color | Owner's decision of 2026-12-22 ([interface principles](branding.md#interface-principles)). `MeetingSessionCanvases.swift`: the buttons of a transcript paragraph, which the parent shows on every paragraph, appear under the pointer, and a paragraph without a name has no empty line. `MeetingHomeList.swift`, `MeetingTranscriptionView.swift`, `FileTranscriptionView.swift`, `CommandModeView.swift` and the pinned speaker strip use `contentBackground` in place of `windowBackground`: the parent's two colors are almost equal, Pichi's are not |
| #1407 and the grounded summary | A separate pull request after the sync; today's behaviour is unchanged. Findings: without the lease, a Whisper-family dictation model can fail memory admission while the summary model is resident (`WhisperProvider.swift:280`, `:324`), so the lease stays for that case. A meeting start during any on-device summary is refused, as in the parent, which is a product decision. Local-endpoint cleanup stays gated during an on-device summary |
| #1363 follow-up | Decision recorded. The parent's stop-after-about-3.5-s behaviour is not used |
| Hardware recommendation | This sync already takes the parent's hardware-aware speech model choice, with GigaAM featured for Russian (`WelcomeView.swift:8-11`). What differs is the setup offer of a cleanup model (the parent's 1375): Pichi offers S1-mini on every Mac; the parent offers nothing when a provider gives no per-hardware recommendation, and its setup then shows an untranslated "not available" state and a Try again that cannot succeed. A separate pull request with a product decision; S1-mini stays in Settings |
| Onboarding default | Done: GigaAM stays featured for Russian when it leads |
| Steps 2 and 3 | Step 2 starts after PR 246 merges and this pull request is reviewed. v1.6.14 is one parent commit (`abbf49907`, 208 files) that conflicts with this branch in 87 files (446 hunks). Audit questions 15 and 16: take the parent's. Of the three reductions in audit question 22, only moving the five Pichi static members of `MeetingTranscriptionCanvasState` into a Pichi file is worth doing; the other two would add parent edits (`handbackDuration` is asserted by a Pichi test, and the deferred block uses six private parent members). Both steps need native acceptance and Russian strings |
| Push and PR | Published as `codex/upstream-sync-39b49777b-20261211`, draft PR 254 on PR 246's branch; the first draft, PR 253 from the app's branch name, was closed. The sync PR cannot land before the refactor PR 246. One pull request for PRs 246, 256 and 257 is prepared and not published; the sync follows it from `92766f1aa`. PR #241 (analytics) is in `main` since 2026-12-18; the merge of `49556f7ce` resolved the files it shares with this sync. The changed-line coverage gate (80 percent of changed Swift lines, required on PRs into main) is met on this branch: against PR 246's head `290d6835f` the gated lines ran at 52.7 percent after the formatting restore, 77.5 percent at `439f3b8bd` and 81.4 percent at `96c493453`, after tests for 79 more lines (section 8). No gate rule for sync PRs was added: the lead session recommended more tests under the owner's delegation. Conflict resolutions and Pichi lines reformatted in the merges count as changes of the branch. PR 249's hardware-bound list exempts only three capture runtime types. |

## 12. Follow-ups that are separate changes

- About 45 Pichi-only `Date` comparisons outside the parent's files (for example `PichiCloudPublicationService`, `AccountLegacyTransport`, `UpdateDMGStager`) can still crash on the early macOS 27.2 betas that #1420 fixes.
- A retried meeting that already has a Pichi `automaticTitle` keeps showing it after a calendar event links, and unlinking restores only the title and base. Clear or restore `automaticTitle` in `linkCalendarEvent` and `unlinkCalendarEvent`.
- `executeCommand` checks image support on the selected model, `callLLM` on the verified model. They can differ.
- Every cached page re-renders on any settings change (works against #1380's goal). Worth a performance look.
- Unused code and strings left behind: `FileTranscriptRelativeDateLabel`, unused projection fields `pendingRevealID`, `filteredEntries`, `MeetingViewPrivateProjection` search and rename fields, `yourDictionarySection`, the voice-summaries task, about 20 catalog keys, and the old combined backup alert key.
- Unsaved or refused private notes stay in RAM after concealment until that profile's meeting is shown again. `flushAndWait` does not wait for retries of a busy off-screen save (also the parent's behaviour).
- Done in this pull request: Command Mode deletes each capture right after it is read and removes leftovers at launch, in a capture folder of its own build. Captures that older Pichi builds left in the shared temp folder are no longer removed by Pichi; macOS clears them over time. The shared `unsaved` bucket is still not removed at a profile transition.
- The parent's first-run model download keeps a pending flag that is retried for ever, from 30 s growing to 5 minutes (`ASRService.swift`, `AppDelegate.swift`, `OnboardingAISetupController.swift`). Worth reporting to the parent.
- The restore of formatting-only lines keeps the old layout in 93 files. A SwiftFormat run over them (for example the optional pre-commit hook) would bring the merge's layout back. Nine lines of `TypingService.swift` keep the merge's layout because `Tests/run_private_capture_feedback_tests.py` looks for that layout; a layout-neutral check would free them.
- `CommandImageSharingConsentTests` leaves two empty preference files of named suites per run, like other tests that use named suites.
- Command Mode images (review of the later Pichi work, section 9): an image attached while consent was on is sent without the image and without a notice when consent is turned off before sending, and no test covers that case. Lower impact: one capture folder serves every chat, so a command in one chat can read or delete another chat's capture, and a second instance of the same build can remove the first one's capture with its launch sweep.
- Stale `meetingSummaryToResume` after a profile switch until the history load clears it (accepted, recorded).
- Pre-existing harness failures (section 8) and the marker fixes made in this sync for harnesses broken since earlier chunks (private profile stores, admitted history writes, admitted pronunciation read, file operation isolation).
- `MeetingCallLink.swift:67` key path to a main-actor function warns (an error in a later Swift mode).
- `docs/development/test-infrastructure-probes.json` still cites stale markers and `Sources/FVServe/main.swift` (now `Sources/FluidVoiceCLI/main.swift`).
- Optional: an optional downstream ref for `scripts/dev/prepare-upstream-sync.sh`, which always starts from `origin/main` and lacked the alignment head.
- The deferred live-transcription branch of Stop (`errorCode` `liveTranscriptionDeferred`) is no longer reached from Stop since 9d29f5b84. `6054a5a3d` makes it keep notes like every other path. Delete the branch, or keep it as a safeguard.
- `CommandImageAttachment.LoadError` ("Couldn't read an image at ...", parent #1409) is not localized.
- The notes editor's VoiceOver label changes language only when the editor is recreated.
- `FileTranscriptionProfileHost` keeps fields the view no longer reads, and `N4FilePrivateProjectionTests` still checks them. The view's own clearing on a profile switch has no test.
- The calendar retry task in `MeetingSessionCoordinator` is not stored, cancelled or awaited. After Stop or a profile switch it can still read the calendar for up to 180 s, though it writes nothing (the parent's behaviour plus Pichi's ownership checks).
- The Dashboard's recent-meeting rows cannot be observed in the test host; only their text helpers are tested.
- `MeetingPrivacyContextTests` (probe `meeting_privacy_context`) fails about 1 run in 100: its JSON check matches digits in random UUIDs. Check only the text fields, or use fixed UUIDs.
- Tests that start a meeting recording (`PichiMeetingPageUITests`, and the older `MeetingCalendarOwnershipPichiTests`) download the live-caption models from Hugging Face into the test home on every run. A substitute model source for tests would keep them offline.
- `TranscriptionFeedbackReporter.presentReport` opens the issue page through `NSWorkspace` with no seam, so a test that clicks Report issue opens the default browser. An early version of a History page test did; the page carries no data and nothing was sent. A URL-opening seam would let tests check the call instead.
- Every worktree's `macos.sh regression` run shares one preferences domain, which keeps what an interrupted run left, such as a file transcript of the page tests. Tests of shared stores must not assume they start empty; the file page tests do not.
- Review nits on the new tests, left as they are: the feedback page's negative checks wait a fixed 0.3 s, the file page check accepts a missing export menu on macOS 27, and the harness's English speech settings suite stays in the test host's preferences (constant values, so order does not matter).
- `PichiCachedPageTests` (added in merge A2) switches profiles through `PrivateProfileService` with an empty prepare step, so the stores it drops from `PrivateProfileObjectCache` are never retired. A test that keeps a profile-cached `.shared` store from before (XCTest builds every test case before the run) then writes where no page reads; that broke the file page tests in full runs until `439f3b8bd`. Retiring the stores in that test's prepare step, or a line in [Testing](testing.md) that tests resolve profile-cached stores on each use, would prevent a repeat.
- Two tests failed in the bisection's subset runs but never in a full run: `MeetingRecoveryTests.testDisablingFluidMeetDuringModelPreparationDoesNotStartCapture` and `MeetingStreamingDiagnosticsTests.testInferenceSpansAreVerboseOnlyOnTheLiveStreamingWorker`. They may need state that the left-out classes set up. Not investigated.

## 13. Divergence before and after

Measured with `divergence-metrics.py`. "Our changes in parent-owned files" is measured from the last synced parent revision: `9912eca0d` before, `39b49777b` after.

| Measure | Before (`974037d57`) | After the merges (`181717d7a`) | Final code (`c234bc81a`) |
| --- | --- | --- | --- |
| Conflicts with `39b49777b` | 137 files, 371 hunks | 0 files, 0 hunks | 0 files, 0 hunks |
| Conflicts with `c5470d03b` (fetched head) | 177 files, 757 hunks | 88 files, 449 hunks | 88 files, 451 hunks |
| Our changes in parent-owned files | 457 files, +70107 / -13959 | 470 files, +70986 / -14015 | 471 files, +71045 / -14031 |
| Parent Swift sources, our changes | 290 files, +35273 / -11900 | 304 files, +37896 / -11928 | 305 files, +37938 / -11942 |

The two bases differ, so the last two rows are not a like-for-like trend. They say how large the Pichi layer is against the parent revision it was last synced to. The remaining conflicts with `c5470d03b` are mostly the v1.6.14 UI redesign (most in `SettingsView.swift` 38, `CustomDictionaryView.swift` 36, `TranscriptionHistoryView.swift` 23, `AISettingsView+AdvancedSettings.swift` 20 and `MeetingTranscriptionView.swift` 20), which is steps 2 and 3.
