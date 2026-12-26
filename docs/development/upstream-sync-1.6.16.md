# FluidVoice 1.6.16 integration

26 December 2026. Branch `codex/upstream-sync-9afa413494`. This is a source integration for Pichi Voice. It does not publish an app release, change the installed app or import FluidVoice user settings.

## Frozen inputs and history

| Input | Git revision |
| --- | --- |
| Pichi origin/main | `ec3356637d8953d78cf96c96fe4a77cf7a984952` |
| Common ancestor from the [previous integration](upstream-sync-683edfa3e.md) | `683edfa3e39ca04572d9f2896af96772a30123ab` |
| [Published 1.6.16](https://github.com/altic-dev/FluidVoice/releases/tag/v1.6.16), 11 more commits, 79 paths | `4dd9735bfd29172a982c3be591e9d536d222ba39` |
| Release merge prepared by `scripts/dev/prepare-upstream-sync.sh v1.6.16` | `f81385c6913bdfe6302ea9a124c312590682ef95` |
| Fetched upstream/main, one later [test and CI change](https://github.com/altic-dev/FluidVoice/pull/1686) | `77561b8ab9e2973c0649ef7a6c3471aefb479484` |
| Separate post-release merge, no application changes | `5ddff13f73cfea189a902b17a915469a17cb6dcb` |

The published macOS stable and beta channels and open downstream pull requests were checked before integrating. Pichi already contained the tags for 1.6.13, [1.6.14](https://github.com/altic-dev/FluidVoice/releases/tag/v1.6.14) and [1.6.15](https://github.com/altic-dev/FluidVoice/releases/tag/v1.6.15), plus 28 later commits. No intervening beta required a separate merge. Git ancestry establishes inclusion. The table distinguishes the public mechanisms from capabilities of private builds.

| Area | Present before this update | What changes here |
| --- | --- | --- |
| Interface and settings | 1.6.14 redesign, shared controls, side-by-side overlay preview, model comparison, picker state, dark controls, copy feedback, layout and dismissal fixes | Seasonal background, search and backup, common page backgrounds and busy-state contrast. Brand colors and system fonts with Cyrillic coverage stay in place. |
| Speech | Cohere v2 and Nano, Fast mode, automatic/manual backup settings, long-dictation and model recovery fixes, repeated Core ML session cleanup | Both SwiftPM lockfiles, the package and Xcode pin [FluidAudio 296b04b](https://github.com/altic-dev/FluidAudio/compare/36b301ce3cb0052079e0d7c4f809713d4e7eb956...296b04be9cb0f05c62bcb0ad12efe54d98c7bf1f) for M1/M2 Fast mode on macOS 26+. Preview waits for the same live session to become ready. |
| Indic | No local Indic engine | Parent's Core ML provider, incremental decoder, archive validation, 26 language routes, three scripts, preview on Apple silicon and suggestion in India time. English stays with existing engines. The time zone opens a choice without picking a language or downloading. A request pins both options. GigaAM remains the Russian recommendation. |
| Dictionary | Saved corrections, manual and learned pronunciations, inspection, undo and a Pichi notice to suppress unnecessary reloads | One replacement notification owned by SettingsStore. The existing explicit boost vocabulary still invalidates recognition. New pronunciations warm in the resident provider, with Pichi's profile isolation, cancellation and bounded caches. Each new file re-evaluates the admitted profiles. |
| Dictation | Per-shortcut settings, browser paste, guarded Spoken Send including Discord, noise and target-change checks, compatible local audio uploads | The current shortcut owner retains partial text subscription across closing Settings. Rebinding drops the old partial. Leaving the profile cancels it. Short non-ASCII words now count by UTF-8 size in the fallback estimator. S1-mini retains its own tokenizer and chunking. |
| Meetings | Calendar, names, notes, listening before assigning a speaker, per-word attribution, boundary fixes, recent meetings, compact Pichi history and the measured recording timeline | Parent pause/resume without creating another session. The microphone and computer tracks keep time with silence, including packets delivered after resume. Manual mic mute is independent. The pill, captions, recording page and menu report pause. |
| Other | Local Year in Review, command images, local file history and OpenAI-compatible audio endpoint | Parent's quieter stale workflow and subsequent synchronization of tests. The upstream-only workflow guards remain in place. |

### Availability and distribution

The public [provider bootstrap](https://github.com/altic-dev/FluidVoice/blob/4dd9735bfd29172a982c3be591e9d536d222ba39/Sources/Fluid/Services/PrivateAIProvider.swift#L429-L439) has no implementation of the private bridge. The identifier `fluid-1.2-splash` and optional preview already existed. Pichi keeps the capability check, the user's selected model, and S1-mini in the open build. The Splash 1.2 model, its 16-language promise and three strengths are unavailable from this source. No surrogate is advertised as Splash.

Indic uses the parent's on-demand download with pinned archive and manifest hashes. The card retains “Built with Indic-Transcribe from Bodhan AI / AI4Bharat.” verbatim in both interface languages. The installed archive must contain LICENSE.md and NOTICE.md. See the [model card](https://huggingface.co/bodhan-ai/indic-transcribe-flex) and [license](https://github.com/Bodhan-AI/bodhan-model-info/blob/main/licenses/indic-open-model-license/v1/Indic_Open_Model_License.md) before any redistribution or hosting. No weights were added. The existing preprocessor tree is unchanged at `348e0f2adf1c9f0d0087b27aae920c2dcc049318`. Signed identity, updater trust, permissions, telemetry policy, personal data exclusions, GPL and copyright remain unchanged.

## Resolution of all 35 release conflicts

Paths in this table are relative to `Sources/Fluid/` or, for tests, `Tests/FluidDictationIntegrationTests/`. Each entry names the overlapping code and what survives.

| Files | Resolution |
| --- | --- |
| `ContentView.swift`, `UI/SettingsSearch.swift`, `UI/SettingsView.swift` | Add seasonal availability and controls alongside the actual screen-context capability, interface language and brand package. Retain setup routing, profile-scoped shortcuts and the parent's single Spoken Send subscription. |
| `Persistence/SettingsStore.swift`, `Persistence/VoiceEngineLanguageCatalog.swift` | Merge Indic, multibyte estimation, seasonal backup and replacement events into Pichi's settings. Keep localized routes, hardware gates, GigaAM ratings and older backups. A desktop-only selection cannot take over the phone. |
| `Services/ASRService.swift` | Keep the parent provider and delayed preview scheduling with the existing Pichi admission, model retirement and measured capture path. No new meeting backend or inference pipeline. |
| `Services/AppSearch/AppSearchService.swift` | Refresh replacement results separately from boost terms. Subscribe and cancel with the active profile. |
| `Services/AutomaticDictionaryTrainingSession.swift`, `Services/DictionaryVoiceSpellingLearner.swift`, `Services/FluidAudioProvider.swift`, `UI/CustomDictionaryView.swift` | Retain validation, queued learns, confirmations and per-profile caches. Remove duplicate notifications. Prioritize the latest committed pronunciation store read in the existing warm-up worker. |
| `Services/DashboardModelRecommendation.swift`, `UI/AISettings/VoiceEngineSettingsViewModel.swift`, `UI/AISettingsView.swift`, `UI/Models/SpeechModelPicker.swift` | Add Bodhan AI, preview and script selection without replacing Pichi's Russian recommendation, imports, provider filters or localized status. |
| `Services/Meeting/MeetingAudioChunkWriter.swift`, `Services/Meeting/MeetingCaptureEngine.swift` | Apply the same pause gate to echo input, live delivery, streaming, diagnostics and writing, respecting prior mute admission. Preserve measured host spans in silent copies. Suppress the silence watchdog for pauses. Bound retained intervals by conservatively coalescing the oldest pair. |
| `Services/MenuBarManager.swift`, `UI/MeetingRecordingPill.swift`, `UI/MeetingFloatingCaptionsPanel.swift` | Share elapsed formatting and pause controls, retain keyboard and pointer targets, profile concealment and translated status. Hide the mic-only action while both tracks are paused. |
| `UI/MeetingHomeList.swift`, `UI/MeetingSessionCanvases.swift`, `UI/MeetingTranscriptionView.swift` | Let the common canvas show through. Keep existing list metadata, live notes, recovery and recording controls. The page can resume even with the pill hidden. |
| `Theme/Components/FluidButton.swift`, `UI/FileTranscriptionView.swift`, `Views/CommandModeView.swift` | Use the parent's adjustable close button and shared canvas with translated hints, file corrections and Pichi theme roles. AppKit decoration stays on macOS. |
| `UI/ReleaseFeaturePreview.swift`, `UI/ReleaseHighlightsContent.swift`, `ReleaseHighlightsPolicyTests.swift` | Retain the renderer and tests for Pichi's own bundled bilingual notes. A parent release illustration must not announce a private engine or replace an earlier Pichi release. |
| `CustomDictionaryManualEntryTests.swift`, `PrivateAIDictationTokenBudgetTests.swift` | Keep replacement, pronunciation preparation and multibyte cases beside downstream learning, prewarm privacy and cancellation tests. Real speech runs separately. |
| `DictationContextCaptureTests.swift`, `SettingsBackupRoundTripTests.swift`, `SettingsNavigationStateTests.swift` | Preserve OCR privacy, accents and context availability. Exercise seasonal visibility, restoration and missing keys. |
| `MeetingRecoveryTests.swift` | Add pause lifecycle, restart and overlay cases to the existing recovery fixtures. Keep Pichi's separate metadata-failure and compressed recording coverage. |

The parent's bit-exact pause test now occupies the MP4 destination in its own disposable folder to exercise the lossless fallback. `Features/Meeting/MeetingPauseIntegrationTests.swift` separately decodes the normal AAC tracks and checks silence, resumed sound and exact frame counts. The new enrollment test uses consecutive admissions without resetting the provider between files.

## Post-release test synchronization

The five conflicts are under `Tests/FluidDictationIntegrationTests/`. `AudioHardwareRecoveryTests.swift` uses the parent's injected input and cycle count with Pichi's delay fixture and provider retirement counts. `MeetingPhase4Tests.swift` drops the empty log exercise and retains the downstream privacy version contract. `MeetingProviderOptionsTests.swift` retains the capability and language tests while removing the redundant default comparison. `MeetingRecordingSourceTests.swift` keeps the scenarios without writing review images. `OverlayCaptionPresentationTests.swift` waits for the actual control with the host menu binding, retaining checks of window visibility, occlusion and reduced motion. The two CI paths stay guarded by the parent repository check.

## Verification and review

AI-assisted integration, with independent source reviews of the capture path at `f81385c69`, the combined model and dictionary changes at `5ddff13f7` and their corrections at `48061e6df`. Review found stale pronunciation decisions across files, script reset on repeated setup and inconsistent pause messages. Each received a regression test. The follow-up preserved anonymous pause status on profile concealment and made overlay tests wait for their own startup callback in `594300df5`.

| Check | Observed result on Apple silicon and Xcode 27.2 |
| --- | --- |
| Portable checks | `bash scripts/dev/check.sh` passed on the two merges. Sync helper fixtures, project generation, lockfile and build setting checks, catalog coverage and workflow guards were inspected. The macOS scheme uses isolated regression settings and the Pichi app identifier prefix. |
| Focused macOS regression | At the source tree of `48061e6df`, 626 passed, 0 failed, 3 skipped of 629. The skipped cases are the opt-in search sidebar, German V3 audio and meeting-language snapshots. Cases include the two-track AAC path, paused and late buffers, pill actions, resident dictionary leases, first preview, model preferences, Russian accessibility text and both appearances. |
| Overlay and menu follow-up | 24 passed on `594300df5` including the pill interaction in both appearances and the menu status. The separate privacy probe retained pause without source metadata during concealment. |
| Actual pronunciation model | The saved-pronunciation test passed on the first final transcription without a live preview, including re-recording and eviction of old references. Separate test home with hash-verified Parakeet TDT v2 and Silero VAD assets from the revisions in `scripts/dev/speech-models.py`. |
| iOS | The simulator test build and two first-use tests passed on iPhone 17, iOS 27.2, including restoration of an unsupported desktop selection. No mobile screens changed. |
| Standalone probes | Page presentation, settings viewport, native window appearance, contrast, command localization, stats, private search, dictionary save, dictation capture admission, API lease, capture feedback and meeting PCM transport passed in their stated scopes. |
| Visual evidence | The Russian page suite saved 124 hosted pictures in light and dark appearances. Checked the language and snowfall row and the speech list with GigaAM selected and Indic available. These are offscreen XCTest views. |

The first localization run was stopped after a trace showed synchronous AppKit replication of each animated particle during full-page bitmap capture. Static localization fixtures now restore the original seasonal preference after testing, while the date, settings, hit testing and real layer construction have separate coverage. A subsequent build caught a missing explicit localization bundle, fixed before the passing run. No product animation was disabled for tests.

No release, signing for distribution, physical microphone or call, M1/M2 speed measurement, or private Splash inference is established by this report. See the pull request for the status of the full CI matrix. The [upstream strategy](upstream.md), [recording reliability guide](recording-reliability.md) and [testing guide](testing.md) remain authoritative.
