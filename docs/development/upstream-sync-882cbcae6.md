# FluidVoice sync to 882cbcae6 (step 2)

## 1. Status

The 19 parent commits after `39b49777b` up to `882cbcae6` are merged with their history: v1.6.14 (`abbf49907`), v1.6.15 (`bfd81e217`) and three later commits. The branch contains Pichi's `main` with release 0.7.1 and the quicker quit after it. Nothing was carried over by hand, so the next merge starts from `882cbcae6`. No file is unmerged and no parent file is missing except its fonts (section 5). Four newer parent commits (23 December 2026) are step 3, on a branch of its own on top of this one: `d0fe3cc5a` (#1646), `4bcb3ba29` (#1647), `9cfed1e0c` (#1656) and `683edfa3e` (#1659, version 1.6.16).

The branch goes into the release after 0.7.1. Section 8 lists the checks and their revisions, section 10 what is not verified, section 11 what the owner has to decide.

This step changes how the app looks: flat cards and buttons, a new Settings window, one "Speech & AI" page instead of three, meeting settings inside Settings. The owner should see it before a release.

## 2. Immutable inputs

| Input | Revision |
| --- | --- |
| Downstream baseline | the common 0.7.0 branch at `f9307f9f2`, which already contains step 1 |
| Later heads of that branch merged in | `e7533dce4`, `59a057d72`, `9e0b8630f`, `c091d1b4f`, `609f015eb`, `453e1d9b7`, `c7227b2f3`, `c5c4aab08`, `5e028d769` |
| `main` merged in | `5f888a39f`: 0.7.0 and the two pull requests after it; then `6641d642a` with the corrections of the independent 0.7.0 review, then `b9421a762`: 0.7.1 and the phone's consent to sharing, then `560e6e63a`: quitting in named steps |
| Common ancestor with the parent | `39b49777b` |
| Upstream targets | `abbf49907` (v1.6.14), then `882cbcae6` |
| Fetched `upstream/main` at the time | `d0fe3cc5a` |
| Branch | `codex/upstream-sync-step-2-rest-20261222` |

Parent commits:

| Commit | Content |
| --- | --- |
| `abbf49907` | v1.6.14, one squashed commit: the new look, "Speech & AI", Settings in its own window, cleanup styles, Cohere v2, generated meeting titles |
| `0cf5bcd83` (#1525), `e4a60b6d8` (#1518), `c5470d03b` (#1520) | A test without a screen, two small layout fixes |
| `8d40e6b00` (#1524) | The Local API accepts OpenAI-style uploads |
| `eafc8902e` (#456) | Nemotron retries once with a fresh compiled model cache |
| `2484fab93` (#1537) | Whisper and Qwen models stay when memory runs low |
| `54b13d2f8` (#1538) | The right audio source in meetings |
| `9a209cd15` (#1545), `bfd81e217` (#1581) | Fast mode for the Cohere models, word order of Parakeet |
| `012c3f1a2` (#1550), `e2299cc9c`, `7d8a6bbba` (#1555) | Less time between Stop and the pasted text, one coordinator for GPU work |
| `555dc708d` (#1548) | Meeting detection stops polling while nothing happens |
| `bc78dd888` | FluidAudio pinned to `36b301ce3` |
| `493c30b4c` (#1466) | Insert Last in the overlay menu stops the recording |
| `5ed4b2c94` (#1639) | Two analytics reports, and off means off |
| `79785d2ea` (#1638) | Settings open faster, page layouts are consistent |
| `882cbcae6` (#1643) | Switches and sliders readable in dark mode |

Commits on the branch, first parent order:

| Commit | Content |
| --- | --- |
| `e923782a8`, `3297351c6` | Wording of three texts of step 1 |
| `e6a8051e6` | Merge of `abbf49907` |
| `a1872e849` | Merge of the common branch at `e7533dce4` |
| `bcfecfb0f` | Merge of `882cbcae6` |
| `7f0316f91`, `dc4eae7a0` | Compile fixes, the common branch at `59a057d72` |
| `7460412fb` to `73b338118` | Tests of the two analytics reports, the drawn switches and the owned stop context; probes follow the moved code; five new parent probes registered |
| `d3fd908af` | Removes the parent's app name, identifier and version that the merge had silently repeated in the project file. Heads before it do not run in Xcode |
| `b82afb090`, `26deccc28`, `5c1c46dbd`, `2c186eb01` | The shared controls compile on the phone, contrast checks of the shared look, two merges of the common branch |
| `6d5c62476`, `fa0b0e2d9`, `d5a2fadeb` | Chosen items stay visible, Settings follow the interface language, documents |
| `74256b68e`, `1c87e3cbe`, `84ed2bd27`, `76606161e` | Tests fitted to the new pages, earlier wording kept, new tests |
| `33caf351d` | Merge of the common branch at `453e1d9b7` |
| `3052f80c4`, `18a62410d`, `69874ee06` | A wider translation check, a test of Cancel in the meeting settings, the parent's fonts left out |
| `1db2fca83`, `8947ec660`, `961416477` | Shortcut keys in Russian, the common branch at `c7227b2f3`, one more translated message |
| `d655fc798` | Views no screen shows any more are the parent's again |
| `c7181158b`, `832ae5189` | The common branch at `c5c4aab08`; a meeting name being typed survives the arrival of the generated one |
| `eaff73c4a` to `2ac196842` | The eight findings of the review, one commit each or two together (section 9) |
| `6f7bb5169` | Two messages call Command Mode by its current Russian name |
| `ae9e4d2d5`, `16543268a` | The launch offer of Fast mode is the parent's again; a test of the folder import in the model picker |
| `ee00bfda6` | The Russian page test opens every page and keeps a light and a dark picture of each |
| `596be3127`, `3cbb54821` | Layout of four places the merge touched, one of them the parent's text again; the common branch at `5e028d769` |
| `fcac66d11` | The retry of a failed Nemotron load clears only Pichi's own compiled models (section 9) |
| `710ccb9b7` | Merge of `main` at `5f888a39f` (section 4) |
| `a1bc17a3e`, `6508fc6c8` | Ten rows on the pictures of the Russian pages; the size of the divergence |
| `d0619faef` to `9fdfcb7ed` | Corrections after the first tests and pictures of the merged tree (section 5) |
| `01c5c860f`, `e69552210` | The filters beside the title of a model page stay whole; menus open in the current theme and language (section 9) |
| `843cf0e18` | Merge of `main` at `6641d642a` (section 4) |
| `dac778342`, `4cdd7c6a6` | Two rows of the Settings window (section 5) |
| `c4bfa30f1`, `32d93f759` | One test and two entries of the skip registry, after the whole macOS run (section 8) |
| `8f9db6dee` | Merge of `main` at `b9421a762` (section 4) |
| `79ca99a87` | The parent's two tests of its own models are the parent's again; their skip comes from a Pichi file (section 7) |
| `0ebaf7099` | The test of the Files page starts from an empty list (section 8) |
| `0feabbc05`, `9430fb8fc` | Two findings on the pull request (section 9) |
| `df8cc5f04`, `13d3c45cc`, `1975f1cd0` | Tests of what this step brings (section 7) |
| `66df8a3f0`, `95085d691` | Words that stayed in the wrong language (section 5) |
| `91ecd71b6` | Merge of `main` at `560e6e63a` (section 4) |
| `4ee7b69fb`, `eccb319be`, `2a19c1444` | A page shown by a test has the language and the appearance of the app; two windows are opened in both languages (section 7) |
| `f730e81db` | Return and Escape in pop-ups (section 9) |
| `00b8c12ac`, `ee64364fc` | Names of menus on macOS 27 (sections 5 and 7); the test of the Files page speaks the interface language |
| `9b96ee5db` | Errors and crashes of an earlier version leave the detailed report (section 9) |
| `8be12fcac`, `77a980b2b` | Two hurried tests ask a second time: for a title whose reason the new page had just cleared, and for a drop-down that a click did not open |

## 3. Owner decisions

| Topic | Decision |
| --- | --- |
| Direction | Stay as close to the parent as possible and make the app faster (2026-12-22). Where the parent now does what Pichi code did, the parent's code stays and Pichi's goes (section 6) |
| Recording when the meeting app quits | Unchanged from step 1: Pichi records until the user stops |
| Installation events in analytics | Unchanged: they do not depend on the analytics switches |
| Order | Quality before the date: the step goes into the release after 0.7.0 |

## 4. Conflicts

| Merge | Conflicted files | Hunks |
| --- | --- | --- |
| `e6a8051e6` (`abbf49907`) | 89 | 456 |
| `bcfecfb0f` (`882cbcae6`) | 45 | 127 |
| Later heads of the common branch | 1 (`MeetingHomeList.swift`) | |
| `main` at `5f888a39f` | 12 | 21 |
| `main` at `6641d642a` | 3 | 3 |
| `main` at `b9421a762` | 2 (`privacy.md`, `project.pbxproj`) | |
| `main` at `560e6e63a` | 1 (`upstream.md`) | 1 |

### `abbf49907`

Most of the 456 hunks are one change. The parent replaced fonts, colours and glass by roles everywhere: `.font(theme.typography.x)` became `.fluidText(.role)`, `theme.palette.*` became `theme.look.*`, `.fluidGlassAction()` became `.fluidAction()`, `Divider()` became `FluidHairline()`. Pichi had changed the same lines for translation, brand, contrast and private profiles. They were settled by one rule: **the parent's structure and look, Pichi's words and behaviour.** Text goes through the String Catalog, brand names through the brand package, a hidden private profile still hides or disables the page.

The rule alone settles these files (hunks): `CustomDictionaryView` 36, `TranscriptionHistoryView` 24, `AISettingsView+AdvancedSettings` 20, `DashboardView` 17, `DictionaryWordWizard` 17, `RewriteModeView` 17, `AISettingsView+AIConfiguration` 15, `FeedbackView` 15, `StatsView` 12, `StatsHighlightsView` 11, `StatsActivityView` 10, `StatsShareCard` 8, `AddProviderSheet` 7, `FluidIntelligenceLiveSection` 7, `NativeButtonStyles` 6, `MeetingAssignSpeakersSheet` 5, `OverlayAppearanceEditor` 5, `StatsTodayHero` 5, `AnalyticsPrivacyView` 4, `DictionaryAudioInspectionView` 4, `FileTranscriptionView` 4, `FluidIntelligenceDemoView` 4, `HistoryTextComparisonView` 3, `MeetingSummaryView` 3, `OnboardingAIEnhancementStepView` 3, `StatsHeatmapView` 3, and with one or two hunks `FluidGlassControls`, `FluidManagementSheet`, `FluidDropdown`, `FluidEditControls`, `FluidOutlinedButtonStyle`, `DictationScreenContextSettings`, `DictionaryHomeList`, `MeetingAgentIntegrations`, `MeetingSummaryComingSoon`, `OnboardingPolishPracticeView`, `OnboardingShortcutKeycap`, `OnboardingTryoutStepView`, `DictionaryMatcherExperimentSettings`, `HistoryInlineAudioView`, `MeetingModelSettingsSection`, `SearchableModelPicker`, `CommandModeView`, `AutomaticDictionaryCorrectionOverlay`, `CommandSessionSidebar` and `DictationMutedIndicator`.

Files with a decision of their own:

| Path | Hunks | Why both sides changed it, and what stays |
| --- | --- | --- |
| `UI/SettingsView.swift` | 24 | The parent rebuilt Settings as a separate window with its own rows and groups. Its structure stays; Pichi's helper rows, text colours and microphone row are gone. Backup confirmation, documentation buttons and translations stay |
| `UI/MeetingTranscriptionView.swift` | 21 | The parent moved the meeting settings from a sheet into Settings and names meetings itself. Drafts, errors and dialogs stay in Pichi's private projection, so a profile change clears them; every action still checks the profile |
| `ContentView.swift` | 14 | The parent's sidebar, toolbar, pop-up menus and Settings window. Pichi's window closes while the private profile is hidden and hands the interface language and tint to pages drawn in a nested host |
| `UI/MeetingRecordingSettings.swift` | 11 | One embedded page instead of a sheet with a section rail. Pichi's location, own voice, call microphone and system audio settings are groups of that page; the language is checked against the model again after Cancel |
| `UI/MeetingHomeList.swift` | 10 | The parent's list header with its search field, and short rows. Pichi keeps per-meeting availability, transcript search, the saved location line and the row's full menu over the title |
| `UI/ChangelogView.swift` | 7 | The parent's look around Pichi's parsed notes with checked links |
| `Theme/AppTheme.swift` | 4 | The parent's `AppTheme.Look`, filled from the active brand package in `Branding/BrandLook.swift` |
| `Theme/FluidTypography.swift` | 1 | Pichi keeps Apple's fonts (section 5) |
| `Services/GlobalHotkeyManager.swift` | 4 | The parent's start, retry and health check of the shortcut listener. Pichi's own start-up task and its generations are gone |
| `Services/AppServices.swift` | 1 | The parent's one shared shortcut listener next to Pichi's private profiles |
| `Services/Meeting/MeetingSessionCoordinator.swift` | 4 | The parent's title generation and `changeSavedTitle`. Pichi's rename of a meeting in progress, owner check, save order and location observer stay |
| `Services/Meeting/MeetingAutoDetector.swift` | 2 | Both new fields stay: the parent's browser evidence and Pichi's call module |
| `Services/Meeting/MeetingSummaryProvider.swift` | 3 | The parent's page name "Speech & AI" in Pichi's translated texts; Pichi's verified model configuration stays |
| `UI/MeetingDetectionPrompt.swift` | 5 | The parent's card, which now also draws the example in Settings, with Pichi's translated texts and brand mark |
| `UI/MeetingCalendarConnection.swift`, `UI/MeetingCalendarSettings.swift` | 2 | The parent's calendar sheet and one shared connection |
| `UI/MeetingSessionCanvases.swift` | 4 | The parent's canvases inside Pichi's concealment check |
| `UI/AISettingsView+SpeechRecognition.swift`, `UI/WelcomeView.swift` | 4 | The parent's `SpeechModelPicker` and the shared recommendation. Folder import, details and ratings of Pichi's models moved into the picker |
| `UI/ReleaseHighlights*.swift`, `UI/ReleaseFeaturePreview.swift` | 8 | Pichi's cards from its own bilingual notes stay |
| `UI/AppNavigationState.swift`, `UI/SettingsSearch.swift`, `UI/AppSearchResultsView.swift` | 8 | The parent's page and row names, translated |
| `Persistence/SettingsStore.swift` | 3 | The parent's Cohere v2 cases next to GigaAM |
| `Persistence/BackupService.swift` | 3 | The parent's cleanup modes in the backup, Pichi's removal of credentials and profile-bound stores |
| `Persistence/SettingsStore+CommandMode.swift`, `Networking/ParakeetArchiveDownloader.swift`, `Persistence/VoiceEngineLanguageCatalog.swift` | 3 | The parent's wording, translated; the parent's Cohere languages |
| `Services/ASRService.swift` | 1 | A model switch drops the parent's cached engines and GigaAM's. Pichi still waits until their memory is released |
| `Services/DictationStopSnapshot.swift`, `Services/PrivateAIProvider.swift` | 2 | The parent's cleanup modes and language list, resolved through Pichi's route |
| Tests: `MeetingRecoveryTests` 3, `SettingsNavigationStateTests` 2, `SpeakerTurnMergingTests` 1, `ReleaseHighlightsPolicyTests` 1, `run_meeting_backup_refresh_tests.py` 3, `run_meeting_picker_tests.py` 1, `run_page_presentation_tests.sh` 1 | 12 | Both sides' tests; section 7 |
| `Info.plist`, `.github/workflows/pr-archive.yml` | 2 | Pichi's version keys; the workflow runs only in the parent's repository |

### `882cbcae6`

| Path | Hunks | Why both sides changed it, and what stays |
| --- | --- | --- |
| `Analytics/AnalyticsService.swift`, `AnalyticsDatabase.swift`, `AnalyticsIdentityStore.swift`, `AnalyticsEvent.swift`, `AnalyticsSystemConfiguration.swift`, `Persistence/SettingsStore.swift`, `UI/AnalyticsPrivacyView.swift` | 36 | The parent's two reports, each with its own ID, database, network session and durable deletion. Pichi's own consent gate, marker file, dialog and weekly hold are gone. Reports stay per private profile; the trusted configuration, the upload allowlist and Pichi's meeting, error, crash and installation events stay. See `analytics.md` |
| `ContentView.swift` | 11 | The parent's order at Stop: the field is captured, the window and context are read in parallel with recognition, History and statistics are written after the paste. Pichi's private output owner writes the row to the profile that made the recording, also when that profile was hidden meanwhile |
| `Services/TypingService.swift` | 5 | The parent takes the state before the paste while the text is being prepared, and only when paste alerts are on. Pichi keeps the check of the exact field captured at Stop and the profile check before every write |
| `Services/PasteDeliveryCoordinator.swift` | 2 | The parent's `beforeCommandPost` next to Pichi's `targetIsReady`; Pichi's clean-up of the temporary clipboard text |
| `Services/ASRService.swift` | 6 | The parent's preview protocol and intervals replace Pichi's `IncrementalDictationPreviewProviding`; GigaAM keeps its own interval |
| `Services/WhisperProvider.swift` | 7 | The parent's memory guard. Pichi's fixed meeting configuration, file fingerprint and cancellable native load stay |
| `Services/PrivateAIIntegrationService.swift` | 3 | The parent's GPU coordinator around Pichi's selected provider and its token limits |
| `Services/CohereV2Provider.swift`, `Services/SpeechModelInstallationSnapshot.swift`, `UI/Models/SpeechModelPicker.swift`, `UI/AISettings/VoiceEngineSettingsViewModel.swift` | 7 | The parent's Fast mode, next to Pichi's folder import and model details |
| `Services/DictationAIPostProcessingGate.swift`, `Services/DictationStopSnapshot.swift` | 2 | The parent's `privateAIAvailable` replaces Pichi's own branch |
| `Services/FluidAudioProvider.swift` | 1 | The parent's preview protocol; the phone keeps its processor choice |
| `UI/SettingsView.swift` | 8 | The parent's `SettingsPersistentScrollView`, switches and sliders. Pichi's analytics confirmation is replaced by the parent's |
| `Persistence/SettingsStore+LaunchAtStartup.swift` | 2 | The asynchronous reading that 0.7.0 already had |
| `Services/Meeting/MeetingSessionCoordinator.swift`, `Services/MenuBarManager.swift`, `UI/MeetingHomeList.swift`, `UI/MeetingSessionCanvases.swift` | 6 | The parent's `captureSourceName`, translated. A recording in one room says so |
| `UI/MeetingCalendarConnection.swift` | 1 | The parent's card with the next meeting instead of Pichi's list of three |
| `UI/ReleaseHighlightsPresenter.swift`, `ReleaseHighlightsView.swift`, `ReleaseHighlightsContent.swift`, `ReleaseFeaturePreview.swift` | 11 | Pichi's notes, and the parent's one-time Fast mode offer. The parent's phone beta links are not taken |
| `UI/OverlayAppearanceEditor.swift`, `UI/Models/ModelsScreen.swift`, `CleanupModelPicker.swift`, `ModelPickerComponents.swift`, `UI/WelcomeView.swift`, `UI/DictionaryAudioInspectionView.swift`, `UI/HistoryInlineAudioView.swift` | 10 | The parent's layout and sliders with Pichi's translations |
| Tests: `AnalyticsDatabaseTests` 2, `MeetingRecoveryTests` 1, `OverlayCaptionPresentationTests` 1, `VoiceModelDeletionTests` 1, `ReleaseHighlightsPolicyTests` 1 | 6 | Section 7 |
| `README.md`, `Info.plist` | 3 | Pichi's |

Five places had no conflict and still needed work:

- The union merge of `project.pbxproj` repeated the parent's app name, identifier and version in Pichi's build settings, and Xcode then looked for another app. `scripts/dev/check-xcode-build-settings.py` finds it; run it after every merge.
- The page inside the new Settings window is drawn in a nested host, which inherits neither the interface language nor the tint. Both are handed on now.
- In the light theme the fill of chosen buttons and of the selected sidebar row was not visible with Pichi's palettes, or its text was dark on the accent. The roles are now mixed from the palette.
- The parent's phone sources share files with the Mac, so the drawn switch and slider compile on the phone, which keeps its system switch.
- The parent passes the words of its shared rows, groups, banners, chips, menus and list headers as plain strings, which SwiftUI does not translate. The controls translate them, and `check-localization.py` now reports a missing one.

### `main` at `5f888a39f`

`main` had taken the parent's window chrome early and had simplified the rows after the owner's look at 0.7.0. The owner's principles of 2026-12-22 ([branding.md](branding.md#interface-principles)) decide where the two disagree: one panel on the left, nothing large that repeats on every row, one page color, a detail in place within 200 ms.

| File | Choice |
| --- | --- |
| `ContentView.swift`, `SettingsView.swift`, `PichiHostedAccessibility.swift`, `NativeSidebarContrastTests.swift`, `run_ui_contrast_tests.sh` | This branch. `main`'s changes were the same chrome, a caption that the new Settings rows replaced, or a second form of one helper |
| `FluidPageLayout.swift` | Both: the parent's page widths, `main`'s 100 ms movement and the list that stays built behind a detail |
| `MeetingHomeList.swift` | The parent's page column with `main`'s page color |
| `MeetingSessionCanvases.swift` | Both: one click renames, the menu of the title offers a generated one |
| `TranscriptionHistoryView.swift` | The parent's row with `main`'s wording of the time |
| `ChangelogView.swift` | `main`'s translated "Latest" |
| `Localizable.xcstrings` | Joined by key, 5034 keys, no key changed on both sides |
| `PichiMeetingCanvasUITests.swift` | Both sets of tests. The speaker menu of a paragraph is drawn by SwiftUI here and appears with the pointer, so its test moves the pointer first |

Places that joined without a conflict and were wrong, fixed in the same commit:

- The parent's pages paint `Look.canvas`, which was the window color. In Pichi's palette the sidebar has that color too, so the edge of the page would have disappeared. The canvas takes `contentBackground` now, and `PichiMainWindowPanelTests` checks it.
- The home page wrote a Russian time ago as "-2 ч". Both of its rows use `AppLocalization.relativeTime`, and `PichiRussianPagesTests` refuses such a time on every page. The two helpers of the parent are its own text again.
- The parent's answer to its Fast mode offer went around the settings of the private profile.

### `main` at `6641d642a`

| File | Choice |
| --- | --- |
| `MeetingHomeList.swift`, `MeetingTranscriptionView.swift` | Both: the parent's titles being generated and `main`'s count of recordings, which clears an old search |
| `privacy.md` | This branch's text about the two reports, with `main`'s longer list of what a meeting recording adds to the detailed one |

Two of `main`'s new tests looked at the old meetings page: the row menu is searched up to the higher first row, and "More" is found by its name instead of a fixed point.

### `main` at `b9421a762`

| File | Choice |
| --- | --- |
| `privacy.md` | Both: this branch's two report switches and `main`'s sentence that an answer goes to the team's Slack channel |
| `project.pbxproj` | Ours, rebuilt with `update-mobile-project.py` for the two new files of the phone. Git had joined both versions of two lines without a conflict |

0.7.1 keeps the page toolbar from changing while SwiftUI takes a page apart, which crashed the app when the main window closed. This step had the same defect; the merged `FluidPageLayout.swift` has the correction, and `PageToolbarTeardownTests` passes the page input that this step added.

### `main` at `560e6e63a`

Quitting in named steps. The conflict was the table of deliberate differences in `upstream.md`, which keeps the rows of both sides.

## 5. Parent changes and Pichi behaviour

### Accepted, and they change Pichi behaviour

| Parent change | Effect in Pichi |
| --- | --- |
| New look (1.6.14, #1638, #1643) | Flat cards, buttons, switches and sliders. Disabled buttons are drawn at 40 percent opacity and search placeholders use the system's faint colour, both below Pichi's former 3:1 rule for such labels |
| Settings window | Settings are a window of their own. Pichi closes it while a private profile is hidden or switching |
| "Speech & AI" | One page replaces Voice Engine, AI Settings and Cleanup Styles; models are chosen from a list with details beside it |
| Meeting settings | A page inside Settings instead of a sheet. Location changes apply at once, the rest with Save |
| Meetings page | Rows no longer show length and number of speakers. Only the next calendar meeting is shown instead of up to three |
| Meeting titles | On macOS 26 Apple's on-device model names a meeting from its transcript, also earlier meetings at launch. The text never leaves the Mac. The app skips languages the model does not write, so Russian meetings keep Pichi's automatic names |
| Cleanup styles | New page with tone levels and email writing. They depend on the parent's own models; Pichi's S1 Mini does not declare them, so Pichi shows the basic choices. The built-in style for Messages, WhatsApp, Telegram and Discord drops the final full stop |
| Stop to paste (#1550, #1555, `e2299cc9c`) | The overlay leaves at once, recognition and the reading of the window run side by side, History is written right after the paste instead of before it. With paste alerts off, the paste is no longer checked and leaves no diagnostics |
| #1548 | Meeting detection no longer lists every app and audio process every two seconds while no meeting app runs |
| #1466 | Insert Last from the overlay menu during a dictation discards that recording, like Escape, and inserts the last text. From the shortcut it does nothing while recording. A recording that belongs to another feature is left alone |
| Shortcut listener | After five failed attempts it stops trying and Settings offer "Try again". It checks itself every 30 seconds |
| #1639 | Turning a report off deletes its ID and unsent data. Section 11 lists the consequences for the owner |
| #1545, #1581 | Cohere v2 and its Fast mode on Mac, offered in the model picker. The parent's one-time offer at launch is for people who used Cohere v2 before its 1.6.15. In Pichi both arrive in one release, so the parent's condition is left as it is and never applies |
| #456, #1537 | Nemotron rebuilds a damaged compiled cache once; Whisper and Qwen stay loaded when memory is low |
| Model switch | The cached engines are dropped. Their memory is still released and joined first |

### Not taken, or only partly taken

| Parent change | Reason |
| --- | --- |
| Schibsted Grotesk, four font files and `ATSApplicationFontsPath` | No Russian letters. Listed in `upstream.md` |
| Recommendation of Fluid Parakeet and Cohere for every language | Cohere v2 has no Russian. The shared policy first asks which packaged model covers the chosen language, so GigaAM stays recommended for Russian |
| "Already focused" for any text field of the same app | Pichi restores exactly the field captured at Stop |
| Release notes in code, phone beta links | Pichi's notes are bilingual files of the release |
| The parent's names for its speech models under the app's name | The provider filter says "FluidVoice / NVIDIA": provider names are attribution, not Pichi's brand |
| "Meeting" as the name of an in-room recording | Pichi gives it the name "In-room meeting" in the interface language. The parent's own default stays untranslated, as its tests expect |

### Small corrections on the new pages

The parent sized its pages for English words, and two of Pichi's cards kept their old shape. The pictures of the Russian pages showed where that hurts. Each correction is a few lines in the parent's file:

| Page | Correction |
| --- | --- |
| Shortcuts | A field without a shortcut uses its whole width, "Auto-send" stands uncut over its switch, the basic cleanup has a shorter Russian name |
| Model picker | The filters beside the title keep their full width once the line fits. The stack shared the room equally between title and filters and cut a Russian caption that had room |
| Settings, Accessibility card | The Russian caption of the button was cut. It is "Открыть настройки" now, as on the microphone card, and the step below it has the same words |
| Settings, Audio | The output menu ends at the right edge of its row and shows the Mac's own speakers in one line, with the Russian tag of the default device too. The parent's stood in the middle of a narrower fixed frame |
| Dictionary | The number of words has Russian plural forms. The counts of spoken formatting go below the title where they do not fit beside it |
| Overlay | The five looks have Russian names |
| Edit Mode | Shorter Russian invitations |
| General | One card "Appearance" instead of two; the actions of the brand package have a line of their own |
| Meeting settings | The location switch and the buttons of the own voice look like the other controls of the page |
| History | The fill of the selected row surrounds its text, and a click anywhere on it selects the row |
| Demo window, own provider, prompt editor, shortcut keys | The ready examples, the name a new provider starts with and what assistive apps read for a key were English in the Russian interface |
| The question about Fast mode, the list of calendars | They speak the interface language. A sheet starts in the language of the process, which is the old one until the next launch after a change of language |
| Meetings, files, the card about a correction | On macOS 27 the round menu of a row told the symbol's own "More" and only then "Actions for ...". The name stands on the symbol now, and both systems tell it once |
| Meeting that stops or is processed | Return in the untouched title keeps the default name a default one, so automatic naming still applies. The parent does the same but locks the title at that time; Pichi's own way to rename then had no such check |

## 6. The parent's code instead of Pichi's

Pichi code that gave way because the parent now covers it:

| Area | Replaced |
| --- | --- |
| Look | Pichi's glass button styles (`FluidGlassProminentActionStyle`, `FluidGlassSecondaryActionStyle`, `FluidDisabledActionStyle`, `FluidQuietActionStyle`, `FluidGlassMenuActionStyle`, `FluidRecordInvitationStyle`), its edits of the premium, accent, inline, compact and icon styles, paired toolbar actions, own search fields, native switches on the Mac, own card and hover looks in statistics, history, feedback, changelog, dictionary and the text comparison |
| Settings | Own helper rows, shortcut boxes and scroll view; the meeting settings sheet with its rail and footer; own screen-context rows |
| Models | The Voice Engine page, own provider rows and error box, own list of blocked model actions, own onboarding recommendation |
| Dictation | `IncrementalDictationPreviewProviding`, the unconditional state before a paste, `completeDictationStopSnapshot`, saving History before the paste, the guard of Insert Last, own start and recovery of the shortcut listener |
| Meetings | The list of upcoming meetings, own duration and relative date helpers, the separate path that changed a saved title |
| Analytics | `DetailedAnalyticsConsentGate` with its marker file, `AnalyticsConfirmationView`, the weekly hold of daily activity, a restore that could switch analytics on |
| Tests | The window double `AssumedVisibleWindow`, own contrast checks of glass |

Kept on purpose:

- Private profiles on every new page, window, report and write.
- Interface language and brand package, also in nested hosts, menus and shared controls.
- `MeetingAutomaticNaming` for meetings that Apple's model cannot name.
- Pichi's bilingual release notes with checked links, the feedback form, inline playback in History and the selectable transcript with corrections.
- Meeting type, system audio, own voice, location and call microphone settings.
- Provider marks with their real owners, GigaAM and folder import in the model picker.
- The trusted analytics configuration, the upload allowlist and the installation, error, crash and meeting events.
- The check of the exact field before a paste.
- From the review (section 9): cleanup styles belong to the private profile, the one shortcut listener follows it, the app-wide accessibility limit is put back after each short one, and every recording ends its preview stream.

## 7. Tests

### Parent tests adapted

| Test file | Change |
| --- | --- |
| `AnalyticsDatabaseTests.swift` | Pichi's trusted test configuration, `summary_date` and the deletion of both reports |
| `SettingsNavigationStateTests.swift` | The brand's name of the meetings page; the screen-context row is hidden where the provider cannot use it |
| `ReleaseHighlightsPolicyTests.swift` | Pichi's release notes policy instead of the parent's highlights in code |
| `PrivateAIDictationTokenBudgetTests.swift` | One parameter of Pichi's provider initializer |
| `MeetingRecoveryTests.swift`, `SpeakerTurnMergingTests.swift` | Position and indentation only |
| `OverlayCaptionPresentationTests.swift` | The parent's test again; Pichi's additions moved to a file of its own |

Two parent tests are about the parent's own Fluid Intelligence models and skip themselves when no provider is registered, as in the parent's public build. Pichi registers S1 Mini at that boundary, which has none of those models. Neither test is changed: `Features/TextModels/ParentCleanupModelTests+Pichi.swift` leaves the registry empty while one of the two runs, so the parent's own condition decides, and a test of its own fails once Pichi has such models. `Tests/skip-registry.json` lists both with the reason.

### New Pichi tests

| Area | Files |
| --- | --- |
| Analytics choices per profile, hidden profile, restored backup | `Features/Analytics/AnalyticsProfileChoicesTests.swift` |
| Every models, settings, history, statistics, feedback, meetings, files and dictionary page in Russian shows no English and no time with a minus sign, with ten rows in each list; Russian words fit the places of a fixed width; the words of shared controls, mode names and shortcut keys | `Features/Localization/PichiRussianPagesTests.swift`, `PichiSharedControlsCopyTests.swift` |
| Generated meeting titles: owner, a title typed meanwhile, also during another transcription, cancellation, default names in both languages | `Features/Meeting/PichiMeetingGeneratedTitleTests.swift` |
| Model advice for Russian and other languages, Cohere, makers' names in the provider filter; hardware, source and folder import in the model picker | `Features/Models/PichiModelRecommendationTests.swift`, `SpeechModelPickerPichiTests.swift` |
| Russian abbreviations and the final full stop in the casual style | `Features/Dictation/PichiRussianDictationStyleTests.swift` |
| The waiting shimmer | `Features/Dictation/WaitingShimmerVisibilityTests.swift` |
| Cleanup styles of each private profile, the shortcut listener after a change of profile | `Features/Settings/CleanupModesProfileTests.swift`, `Features/Dictation/HotkeyProfileSwitchTests.swift` |
| The end of a preview stream without a final pass, the heading of a failed connection in Command Mode | `Features/Dictation/PreviewStreamEndTests.swift`, `Features/CommandMode/CommandFailureHeadingTests.swift` |
| The retry of a failed Nemotron load keeps the compiled models of other apps; the library's folder name | `Features/Models/NemotronCompiledCacheTests.swift` |
| The untouched default name of a meeting that is processed | `Features/Meeting/MeetingWindowAfterStopTests.swift` |
| A menu first opened after a change of theme or language; the words of a button and the place of a menu in a settings row | `Features/Navigation/PichiPopoverEnvironmentTests.swift`, `Features/Settings/PichiSettingsPageTests.swift` |
| The call microphone switch, Cancel in the meeting settings | `Features/Meeting/MeetingCallMicrophoneSwitchTests.swift`, `MeetingModelLanguageTests.swift` |
| Every menu, drop-down, window and pop-up of these pages, opened in Russian, and the states that need a model, a provider, own styles or a month of use | `Features/Localization/PichiRussianPagesTests+Menus.swift`, `+ModelStates.swift`, `+Styles.swift`, `+Windows.swift` |
| How a dictation ends, how Paste Last ends one, which model wakes first after it | `Features/Dictation/StoppedDictationTests.swift`, `PasteLastDictationTests.swift`, `Features/TextModels/DictationWarmUpTests.swift` |
| What the new pages do: the player in History, the choices about reports, events of the meetings page, filler words, the style card | `Features/Dictation/HistoryRecordingTests.swift`, `Features/Analytics/AnalyticsProfileTransitionTests.swift`, `Features/Meeting/MeetingPageEventsTests.swift`, `Features/Settings/FillerWordsEditorTests.swift`, `CleanupModesCardTests.swift` |
| The question before Fast mode, the problems of a Cohere v2 download, its folder | `Features/Models/CohereFastModeConfirmationTests.swift`, `CohereV2StorageTests.swift` |
| A pop-up takes Return and Escape and leaves them no longer to the page below; two windows over a page speak the interface language | `Features/Navigation/PichiPopUpKeysTests.swift`, `Features/Localization/PichiWindowLanguageTests.swift` |

The test program starts in the language that the run before it left in the shared settings, and in the appearance that the Mac has at that hour. A page that a test shows with `PichiMeetingUIHost` has the interface language and an appearance of its own now. The word list was a dark page in a light window, where the system's text colours are black on black, so its test passed at night and failed by day and on GitHub.

The gate on GitHub runs macOS 27, this Mac macOS 26. macOS 27 tells the name of a menu that SwiftUI draws, and the example inside a text field, as text with a font instead of a plain string. The tests took that for no name and found no menu there; `AccessibilityTree` reads both now.

### Interface tests of other branches need the same changes

- An action menu is drawn by SwiftUI and has no `NSPopUpButton`. Find it by name with `centers(ofControlsLabelled:)` and open it with `chooseFromMenu(at:)` of `PichiMeetingUIHarness.swift`. The click needs its mouse release, otherwise the next menu does not open.
- `AccessibilityTree` in `PichiHostedAccessibility.swift` finds drawn controls by name, reads their state and place.
- Spoken Send is on the Shortcuts page, "Delete all" of file transcripts in the list header, and "Connect" of the calendar opens a sheet with the providers.
- The light theme has fixed surface colours.

## 8. Checks run

Each result belongs to its revision. Builds and tests on the shared Mac go through one queue, so the full runs came late; until then the types and the setup of the probes were checked without a build.

| Revision | Check | Result |
| --- | --- | --- |
| `245309378` | Every standalone probe | 122 passed, `update_prompt` is opt-in. The failed ones had lost a text they look for, a source of their list or enough contrast; all pass since |
| `2c186eb01` | Whole macOS XCTest, run directly | Failed: 24 of 5355, 86 skipped. One needs the gate, which runs the tests with real models apart. The other 23 are fitted since: in the product where a text or a control was wrong, in the test where the look changed |
| `961416477` | L0 | Passed in 300 s |
| `6f7bb5169` | The 22 probes whose sources the fixes of the review touch, and `e2e_paste` | Passed |
| `6f7bb5169` | Setup of all 121 probes with a stand-in compiler: the texts they cut out, the files they list | Passed |
| `6f7bb5169` | Type check of the iPhone and iPad app, its module and its tests | Passed |
| `16543268a` | Type check of the macOS module and all 359 test files | Passed |
| `16543268a` | Project settings, mobile project, localization (5036 keys, 20 plural entries) | Passed |
| `0dd3576b2` | L0 | Passed in 164 s |
| `3cbb54821` | Type check of the macOS app, its module and all 359 test files; project settings; localization | Passed |
| `0dd3576b2` | L1 XCTest through the gate, stopped after 8 minutes to free the shared Mac for the release before this step | 2705 passed, 40 skipped, none failed: the classes from `ASRServiceFolderImportTests` to `MeetingParakeetNemotronBackendTests`. The later classes did not run, among them most of the interface tests |
| `fcac66d11` | Type check of the macOS app, its module and all 360 test files; setup of all 121 probes; project settings; mobile project | Passed |
| `fcac66d11` | Compiled entry names of Nemotron against the library's own code, 30 paths | Equal |
| `710ccb9b7`, the merge of `main` | Type check of the macOS app, its module and all 366 test files; of the iPhone and iPad app, its module and its tests; setup of all 121 probes; project settings; mobile project; localization (5034 keys, 20 plural entries) | Passed |
| `710ccb9b7` | L0 | Passed in 160 s |
| `6508fc6c8` | The 31 test classes that the merge of `main` touches | 9 tests failed in 4 classes, all fitted since: six read or clicked `main`'s old meetings page, three compared the words of the Russian pages. The search for the causes also found the lost default title of section 5 |
| `9fdfcb7ed` | The 14 classes that these corrections touch, 238 tests | Passed, 4 skipped |
| `9fdfcb7ed` | Type check of the iPhone and iPad app, its module and its tests; setup of all 121 probes; project settings; mobile project; localization (5039 keys, 20 plural entries) | Passed |
| `16d6d672f` | `SpeechModelPickerPichiTests` and `PichiRussianPagesTests`, 11 tests | Passed |
| `8c6211b5c` | Type check of the macOS app, its module and all 367 test files; the classes that touch the pop-ups and the page host, 8 tests | Passed |
| `843cf0e18`, the second merge of `main` | Type check of the macOS app, its module and all 367 test files; of the iPhone and iPad app, its module and its tests; setup of all 121 probes; project settings; mobile project; localization | Passed |
| `ecc813250` | The six test classes that this merge touches | Passed |
| `ecc813250` | Pictures of the app's own windows in Russian, light and dark, with invented data: the main pages, a meeting that records and one that is processed, the news, the menus and all ten sections of Settings | Looked at one by one. They found the dark menu of section 9 and the two rows of Settings in section 5 |
| `dac778342` | The probes `settings_owned_copy` and `settings_viewport`; localization | Passed |
| `5ab6a5e29` | L0 | Passed in 418 s on a busy Mac |
| `5ab6a5e29` | The iPhone and iPad part of L1 through the gate: the app builds, its integration tests run on a simulator of their own, the skip policy | 545 tests, 48 skipped, none failed |
| `5ab6a5e29` | `PichiSettingsPageTests` and `SettingsNavigationStateTests`, 41 tests | Passed |
| `5ab6a5e29` | Pictures of the app's own windows in Russian: the ten sections of Settings once more, and the overview, models, meetings, dictionary, history and two sections of Settings with the Sber and Alfa brands, light and dark | Looked at. The brands' colors, inks and names hold on every page. The pictures found a Russian word that did not agree in Settings, Overlay, and the second line of the output menu; both corrected next |
| `4cdd7c6a6` | Type check of the macOS app, its module and all 367 test files; localization | Passed |
| `2a860123e` | The macOS XCTest part of L1 through the gate, from start to end | 5388 tests, 88 skipped, one failed; the 56 tests with real models all passed. The one was Pichi's own test of hidden meetings, which nobody had run before: its invented meeting was encrypted and kept its sound in files, a pair the store refuses. The skip policy asked for a reason for the two parent tests of section 7 |
| `32d93f759` | The skip policy on the results of that run, with the two entries added | Passed |
| `32d93f759` | `PichiMeetingGeneratedTitleTests` with the corrected test, 9 tests | Passed |
| `32d93f759` | The probe part of L1 through the gate, 132 probes | Passed. 130 passed at once, `update_prompt` is opt-in, `history_persistence` failed beside other work and passed alone, as the gate allows. The check that failed gives a background clean-up 100 ms to read the history of another install (section 12) |
| `461b9cdb2` | L0, on a Mac with a load average above 800 | Lint passed. `check` stopped at the timing test `test_steps_run_side_by_side_and_keep_their_own_results` of `Tests/test_verify.py`, which `main` has too. Alone it passed three times out of three, and every check behind it passed when started on its own |
| `0f5963fe1`, the merge of `main` at `b9421a762` | Type check of the macOS app (749 files), its module and all 370 test files; of the iPhone and iPad app (294), its module and its 43 test files; setup of all 121 probes; the scripts of `check.sh`; project settings; mobile project; localization | Passed |
| `0f5963fe1` | The 27 probes that compile a file which `main` changed, with the type checker; for real `brand_profile`, `admitted_history_writes`, the three of dictionary corrections, `publication_composition` and `publication_outbox` | Passed |
| `0f5963fe1` | The 12 XCTest classes that this merge touches, 164 tests, among them the closing of the main window and the two skipped parent tests | 158 passed, 5 skipped, 1 failed. The Files page showed a file that a test of another branch had left in the settings which all runs on this Mac share; the test starts from an empty list since `0ebaf7099` |
| `0ebaf7099` | `PichiRussianPagesTests` again, with that file still in the settings | Passed |
| `46c4176c9`, the first head of the pull request | The whole gate on GitHub | Repository checks, SwiftLint, both probe parts, iPhone and iPad passed. macOS XCTest: 5411 tests, 10 failed, 112 skipped; 62.5 percent of the changed lines were tested, 80 are needed |
| `df8cc5f04` | The macOS XCTest part of L1 through the gate on this Mac, with the repository checks and SwiftLint | 5387 passed, 88 skipped, none failed; the 56 tests with real models passed. 68.5 percent of the changed lines |
| `91ecd71b6`, the merge of `main` at `560e6e63a` | Type check of the macOS app (750 files), its module and all 392 test files; of the iPhone and iPad app, its module and its tests; the probes whose sources the merge touches, with the type checker, seven of them for real | Passed |
| `3959788b3` | The whole gate on GitHub | Repository checks, SwiftLint, both probe parts, iPhone and iPad passed. macOS XCTest: 5491 tests, 5359 passed, 112 skipped, 20 failed: 19 did not read the names of macOS 27, one was the word list of section 7. 82.7 percent of the changed lines |
| `f730e81db` | The 14 classes that open a pop-up, a sheet or a drop-down, 151 tests | Passed |
| `00b8c12ac` | Type check of the macOS app, its module and all test files; repository checks and SwiftLint | Passed |
| `fce1cb32f` | The ten classes that read names of menus, started in Russian | 76 of 78 passed. Two of the Files page were in the language of the run before, fixed in `ee64364fc` |
| `ee64364fc` | The whole gate on GitHub, macOS 27 | All six parts passed: macOS XCTest with the tests of real models, both probe parts, iPhone and iPad, repository checks, SwiftLint. 84.3 percent of the changed lines (1776 of 2107) are tested |
| `9b96ee5db` | The queue of 0.7.1 with an error, a crash and a setup event, opened by the old and the new file in a small program; the probes `analytics_config` and `analytics_private_profile` | Without the fix the error and the crash stay, with it only the setup event does; the probes passed |
| `8be12fcac` | The eight classes of analytics, the Files page and the events of the meetings page, 104 tests | Passed |
| `77a980b2b` | Type check of the changed test file; project settings, mobile project, localization, skip policy, SwiftLint | Passed |
| `77a980b2b` | Type check of the macOS app (750 files) without `DEBUG`, as a release build compiles it | Passed |

The whole gate (macOS XCTest with the share of tested changed lines, probes, iPhone and iPad) runs on the pull request.

## 9. Independent review

One independent reader, who had not worked on the merge, read it at `c7181158b` without running anything. Read in full: Stop and the release of the models, typing and paste, the speech providers, analytics, backup, generated titles, meeting detection, the meetings list and the popup window. Settings and the meeting settings were compared line by line with the parent. Of `MeetingTranscriptionView`, `SettingsStore`, the rest of `ContentView` and `MeetingSessionCoordinator` only the changed parts were read. The phone app was not part of it. A script then compared every line the parent added to services and storage with the branch and found no lost parent fix.

Eight findings, all fixed on the branch, each with a test except the last:

| # | Finding | Came from | Fix |
| --- | --- | --- | --- |
| 1 | Cleanup styles were kept in the app's common settings, so all private profiles shared them, and a backup restored in one replaced everyone's | The merge: a new parent file | They are kept and offered their default apps and websites per profile (`SettingsStore+CleanupModes.swift`, `CleanupModesProfileTests`) |
| 2 | After a change of the private profile with another app in front, the shortcut still called the closed window, which refuses to record | The merge: the parent has one listener for all windows and no profiles | The listener lets go of the old window (`GlobalHotkeyManager+Pichi.swift`, `HotkeyProfileSwitchTests`) |
| 3 | The same listener kept the previous profile's shortcuts and its hold or toggle mode | The merge | It takes over the settings of the profile that opened (same files) |
| 4 | A limit of 50 to 250 ms for one question about the focused field stayed for the whole process and replaced the 2 seconds set at launch. A slow app then failed the exact-field check and got no text | Five places are the parent's, one is Pichi's own and older | The limit of the process is put back after each question; the typing probe checks it and reads every source file for a new place |
| 5 | A name typed while a meeting is transcribed again could be replaced by the generated one | The merge: Pichi's rename path ignored the parent's `replacing` | The path checks it (`PichiMeetingGeneratedTitleTests`) |
| 6 | "Skip silent recordings" left the preview stream of Cohere v2 or Nemotron open, and the next dictation could lose its first second | The parent | Every recording ends its stream before its model is released (`PreviewStreamEndTests`, `dictation_capture_admission`) |
| 7 | In Russian a failed connection in Command Mode had the general heading instead of its own, because the parent looks for its English text | The merge | The opening is recognised in every interface language (`CommandFailureHeadingTests`) |
| 8 | "Cancel" in the question about going back to an earlier version was not translated | The merge | Translated |

A later comparison of each of the 19 commits with the merged code found one more:

| # | Finding | Came from | Fix |
| --- | --- | --- | --- |
| 9 | After a failed Neural Engine load the parent's retry (#456) removed the folder where the FluidAudio library keeps the compiled Nemotron models of every app of the user, so Pichi would have thrown away FluidVoice's copies too | The merge: for the parent it is the only app in that folder | Only the entries of Pichi's model go (`NemotronProvider+Pichi.swift`, `NemotronCompiledCacheTests`) |

Pictures of the real window in both appearances found another:

| # | Finding | Came from | Fix |
| --- | --- | --- | --- |
| 10 | A menu or other pop-up of the new design that was first opened after a change of theme or language kept the old ones, for example a dark Help menu in the light window. SwiftUI refreshes a view's copy of the whole environment only for values somebody has read from it | The parent | The pop-up takes the environment at the moment it opens (`FluidPopover.swift`, `PichiPopoverEnvironmentTests`) |

The automatic reader of the pull request found three more, all real:

| # | Finding | Came from | Fix |
| --- | --- | --- | --- |
| 11 | Up to 0.7.1 a person who switched detailed analytics off and on again before the clean-up ran left only a marker file that asked for it. The parent's identity store does not know that file, so reports from before the opt-out could still have been sent after the update | The merge: Pichi's own opt-out went, its unfinished job stayed on disk | The store takes the request over before it opens (`AnalyticsProfileChoicesTests`) |
| 12 | Cohere v2 was installed into the FluidAudio library's shared folder, which also holds FluidVoice's copies. Removing a model in Pichi would have removed it there, and the models page, which looks in Pichi's folder, showed a downloaded model as not installed | The merge: for the parent it is the only app in that folder | The catalog uses Pichi's folder (`AppModelPaths.swift`, `CohereV2StorageTests`) |
| 14 | Up to 0.7.1 one queue held every report. An error or a crash that still waited there at the update stayed in the detailed report, which would have sent it even after the daily report, the one that carries errors and crashes now, had been switched off | The merge: the parent has no such events, its own old activity is deleted at that point | They are deleted with the old activity (`AnalyticsDatabase.swift`, `AnalyticsErrorCodeTests`) |

It also asked to move the choice of Fast mode in `ASRService.swift` behind the contract of the providers. That is the parent's own code, taken as it is, so it stays.

The tests of step 3, which opens more pop-ups than this one, found another:

| # | Finding | Came from | Fix |
| --- | --- | --- | --- |
| 13 | A pop-up of the new design took no Return and no Escape. In this step that is the Settings window: Escape closes it, Return saves the meeting settings, ⌘Return sends feedback. The parent makes the window during the update of the page below, and SwiftUI then registers the keyboard shortcuts inside with that page. Measured with the parent's own file in a small test program, not in the running app. The window opens right after the update now | The parent | `FluidPopupWindow.swift`, `PichiPopUpKeysTests` |

Findings 4, 6, 9, 10 and 13 are worth reporting to the parent: its retry clears Pichi's copies in the same way.

## 10. Not verified

- The app in a person's hands. The changed windows were looked at as pictures (section 8), taken by a test from the app's own windows; nobody has worked with the running app yet.
- A signed build, a real iPhone or iPad, and an update of an installed copy.
- Real services and models: Cohere v2 and Fast mode, the time from Stop to the pasted text in other apps, Apple's on-device meeting titles, the calendar sheet with a real account.
- What Apple's model writes for Russian. The code asks the system for the supported languages and skips the others.
- The consent cards of Command Mode, left over from step 1.

## 11. Open owner decisions

| Question | Recommendation |
| --- | --- |
| The new look | Accepted by the owner on 2026-12-23 from pictures of every page; a signed build on the owner's Mac comes before the release |
| Analytics (#1639): a person who had turned detailed analytics off will also stop sending the daily activity, error and crash reports, because one switch became two and both take the old answer. The page about privacy promised so far that these reports stay on. A person who never answered keeps both on, as before | Accept, off then means off. The other way is to leave the daily switch on for them, one condition in `AnalyticsIdentityStore`. The charts of active profiles move from `daily_summary` to `active_user`, whose random ID is a new one (`analytics.md` describes the counting across the update) |
| The casual style drops the final full stop in Telegram, WhatsApp, Messages and Discord when on-device cleanup is on | Accept as the parent's default, or set the built-in "Personal" style to a neutral tone for Pichi |
| Should the default meeting summary read the meeting notes? Today only templates and the person's own prompt do | Separate product change |

## 12. Follow-ups

- Step 3 (section 1) follows on its own branch. It finishes the look that this step brings, so both belong in one release.
- Generated meeting titles on iPhone and iPad are not switched on.
- Tell the parent about findings 4, 6, 9, 10 and 13 of section 9.
- The keyboard shortcuts of a page that is not on screen still work, in `main` and in the parent too. The app keeps visited pages and builds some ahead, and ⌘N on the files page presses "New recording" of the hidden meetings page instead of opening a new transcript. Measured with `AppPageHost.swift` itself in a small test program, not in the running app.
- Older sheets start in the language of the process as well, for example the word editor, the export of a report and the cloud settings. After a change of the interface language they follow it only from the next launch. `main` does the same; step 3 turns most of them into pop-ups, which follow it at once.
- The gate could give the test program its language and appearance at the start, so that a run no longer depends on the one before it or on the hour.
- Deleting a Nemotron model leaves its compiled copies in the FluidAudio folder, in the parent too.
- The bilingual notes of the release that ships this step must describe the new look, Settings and "Speech & AI".
- Pichi's Russian release notes write "Command Mode" while the app says «Режим команд».
- The probe `history_persistence`, the same in `main`, waits a fixed 100 ms in its scenario of an import that finishes during a clean-up. On a busy Mac that is too short. `2c8d61430` corrected the same wait in the scenario before it; this one is corrected on a test branch of its own.

## 13. Divergence from the parent

Swift files that exist in the parent, compared with the parent revision of the time:

| | Parent files | Files that differ | Lines Pichi adds | Parent lines missing |
| --- | --- | --- | --- | --- |
| Sources, `main` at `6641d642a` against `39b49777b` | 452 | 313 | 39 074 | 12 643 |
| Sources, this branch with it against `882cbcae6` | 484 | 331 | 38 567 | 12 232 |
| Tests, `main` at `6641d642a` against `39b49777b` | 192 | 100 | 30 213 | 1 324 |
| Tests, this branch against `882cbcae6` | 201 | 101 | 29 920 | 1 335 |

The parent changed 259 files in this step (24 thousand lines added, 10 thousand removed) and Pichi's own lines in parent files still became fewer. Of the parent's 33 new Swift source files 13 are identical in Pichi. The others differ by translation, brand or private profiles. The largest differences are in `MeetingRecordingSettings.swift` (Pichi's own groups), `ModelsScreen.swift`, `FluidModelLogo.swift` (typed provider marks), `CleanupModesCard.swift` and `SpeechModelPicker.swift`.
