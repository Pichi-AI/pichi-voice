# FluidVoice sync to 683edfa3e (step 3)

## 1. Status

The four parent commits after `882cbcae6` are merged with their history: dead code out (`d0fe3cc5a`, parent 1646), Year in Review in Stats (`4bcb3ba29`, parent 1647), one set of shared buttons and controls (`9cfed1e0c`, parent 1656) and version 1.6.16 with a safer Spoken Send (`683edfa3e`, parent 1659). They are the last commits of the parent at the time of this step. The branch stands on [step 2](upstream-sync-882cbcae6.md) and contains Pichi's `main` with 0.7.1. Nothing was carried over by hand, so the next merge starts from `683edfa3e`.

Steps 2 and 3 go to `main` together in pull request 294, which replaces the one of step 2 alone, and ship as 0.9.0. The branch contains `main` with 0.8.0. Section 8 lists the checks and their revisions, section 10 what is not verified, section 11 what the owner has to decide.

Steps 2 and 3 belong in one release: step 2 brings the parent's new look and step 3 finishes it on every page, so the owner looks at the new look once.

## 2. Immutable inputs

| Input | Revision |
| --- | --- |
| Downstream baseline | step 2 at `f232fc1da`, which contains `main` at `6641d642a` (0.7.0); merged in again at `0ebaf7099` |
| `main` merged in | `b9421a762`: 0.7.1 and the phone's consent to sharing, then with step 2 `560e6e63a`: quitting in named steps |
| Common ancestor with the parent | `882cbcae6` |
| Upstream targets | `d0fe3cc5a`, `4bcb3ba29`, `9cfed1e0c`, `683edfa3e`, one merge each |
| Branch | `codex/upstream-sync-step-3-20261223`, local |

| Merge | Content |
| --- | --- |
| `a369af17d` | `d0fe3cc5a`: unused code, dependencies (AppUpdater, PromiseKit) and measuring targets out, standalone tests become XCTests |
| `cec1864ca` | `4bcb3ba29`: a story about the year in Stats, a card to share, an invitation on Home and a notification |
| `6e4947389` | `9cfed1e0c`: one button, switch, field, chip, warning and progress bar for the whole app, pop-ups instead of sheets |
| `9bc9b1363` | `main` at `b9421a762` |
| `147e44b3e` | Pichi's own last system buttons, switches and choices move to the shared look |
| `aca768d93`, `f6adffe3e` | Found by tests: a test can name the folder of the correction archive; the two meeting buttons of the window toolbar have names |
| `c9650d900` | Found on pictures: notices over other apps and the setup are whole and readable in Russian and in the light theme |
| `977598297`, `60c9b288a` | A test for a question that opens inside a pop-up; two probes get the shared controls and settings that they compile with |
| `082148c8b`, `fc56b5c2d` | Found on pictures: the shared look belongs on each button, not on a group with texts; the options of a correction and the widest notice are whole |
| `3139740da` | `683edfa3e`: Spoken Send, Cohere, ends of words, turns of speakers, the choice of a cleanup model, the What's new window |
| `6fa19f26a` | Leftovers of older merges that the parent had long removed; quotation marks of the interface language |
| `df0e18a9a` | A test that reads the windows over a page in Russian: a new provider, its form, what the app collects |
| `ade5e5168` | Tests of the verify tool that counted on the old, longer list of probes |
| `db931c9dc` | The parent's test of an unread paste is the parent's again; its skip comes from a Pichi file (section 7) |
| `5d35d72fc`, `e17eff6fe` | Step 2 at `0f5963fe1` and `0ebaf7099`: the skips of two more parent tests from a Pichi file, a steadier test of the Files page |
| `121e36477` | Tests follow the pop-ups, the fields and the drop-downs of this step |
| `5cc1b0472`, `faf0736b2`, `ba2be6886`, `55cadde62` | Step 2 at `91ecd71b6`, `f730e81db`, `fce1cb32f` and `ee64364fc`: its tests of every page, `main` at `560e6e63a`, Return and Escape in pop-ups, names of menus on macOS 27 |
| `22648d9e1`, `061067fc9` and the merge after them | Step 2 at `714f409da`, `8be12fcac` and `77a980b2b`: errors and crashes that 0.7.1 left in the queue of the detailed report, steadier tests of the meetings page and of drop-downs |
| `32108abfa`, `0d1d34b0b` | Tests of the account page and of the correction window |
| `d4e7444b2` | The window that shares a slide of the year speaks the interface language |
| `35299f367`, `e5d25a2fc`, `3cd264414`, `3f1e464a7` | Pages open with less work: a dictionary row with one spelling is drawn once, and answers that have not changed no longer redraw the pages behind the open one |
| `aa5022270` | A finished row of the meeting list says again how long the meeting was and how many people spoke. A commit of its own; the owner accepted it (section 3) |
| `9804f8603`, `2f8bd356d` | `main` with 0.8.0 and the last corrections of that release (section 4) |
| the commit "Align the texts and buttons of the Home page" | The symbols of the setup steps take one column, so their texts start on one line; the quiet buttons of Home stand on the page's edge with their text |
| the commit "Add the release text of 0.9.0" | The notes in both languages with the picture of the new look |

## 3. Owner decisions

The owner asked on 2026-12-23 to prepare the newest parent commits "for merging, consolidation and harmonisation by the same rules" as the steps before: a real merge of the history, the parent's code where it now does what ours did, no Pichi feature lost, quality before the date.

On the same day the owner saw pictures of every page before and after and accepted the new look, with the length and the number of speakers in the rows of the meeting list. The steps of "Finish setup" on Home had to start on one line.

## 4. Conflicts

Rule: the parent's look and structure, Pichi's words, privacy and behaviour.

| Area | Resolution |
| --- | --- |
| Removed parent code | Removed here too. `MeetingSpeechActivityDetector.swift` stays, because Pichi's meeting pipeline and the phone use it; only its dead playback policy is gone. The vendored `Vendor/TranscribeCpp` stays |
| `PrivateAISettingsController`, `TranscriptionHistoryStore` | The parent's new test seams are taken. Pichi's live versions write through the signed-in profile, and each profile keeps its own recordings |
| `SimpleUpdater`, `DebugLogger`, `FileLogger`, `KeychainService` | The parent's shorter code with Pichi's translated messages and profile guards |
| Year in Review | The parent's story, player, drawings, card and counts as they are. All sentences, counts, hours and drawn words come from the String Catalog (186 new keys, 17 with plural forms) |
| Year in Review and profiles | The invitation, the answers of the story and the hidden banner belong to one profile; the story closes when the profile is concealed |
| Pop-ups | The parent turned most sheets into pop-ups. Pichi's rule that a concealed profile closes them without counting as an answer is now part of the shared `fluidPopup`; the separate `PichiPopup.swift` is gone |
| Setup of a new installation | The parent's setup is always dark. Pichi's follows the light or dark theme, so its colours come from the theme |
| Meeting page | Pichi's own page headers are gone. A meeting has the parent's back bar, and the window toolbar has "New recording" and the settings of meetings |
| Correction window after a dictation | Pichi keeps the shared list of corrections, automatic saving, undo and the countdown. The parent's options screen replaces a menu that Pichi never showed |
| Phone | Shared buttons are 44 points high and switches stay the system's |
| Spoken Send (`683edfa3e`) | The parent's code as it is. In Pichi the countdown and the send also end when the signed-in profile is left, so the parent's new conditions stand beside that one |
| Turns of speakers (`683edfa3e`) | The parent moves a single word to the speaker beside it by its capital letter, punctuation and the pauses. Pichi hears who speaks and keeps that evidence with each word, so the rule applies only to a track where no row has such evidence or an edit by the user |
| Choice of a model (`683edfa3e`) | The parent's badges and its note about models left out of the list. The note is a whole sentence of the interface language, not English parts put together |
| What's new (`683edfa3e`) | The parent's cards scroll in a low window. The text of the cards comes from Pichi's bundled notes |
| `project.pbxproj` (`683edfa3e`) | The parent changed only its version. The automatic merge put the parent's version, bundle identifiers and product names beside Pichi's without a conflict, so the file was put back as Pichi had it |
| 0.8.0 (`9804f8603`) | Thirty files. The page of the new look with the behaviour of the release: correction in place, sound from a word, one scroll of all transcripts, small screens. The page of AI agents is built of the shared rows, buttons and switches |
| The last corrections of 0.8.0 (`2f8bd356d`) | Four files. A running summary no longer holds the meeting page, so the back bar is always open and every section can be read. The notice about a meeting without speakers uses the shared button; the note about extended processing names the page "Speech & AI" |
| `main` at `b9421a762` | `docs/product/privacy.md` (both texts), and the probe of the correction timing: the parent removed it, 0.7.1 gave it a check of Pichi's own rule, so it stays as a Pichi probe |

## 5. Parent changes and Pichi behaviour

### Accepted, and they change Pichi behaviour

- Buttons, switches, fields, warnings, chips and progress bars look the same on every page. A warning no longer has its own colour; red marks only what deletes or stops something.
- Provider settings, prompts, a dictionary word, the people of a meeting, a report from History and several other questions open as pop-ups over the page instead of sheets.
- Stats shows "Your year out loud" from 15 December to 14 January once there are 20 dictations on 5 days. Home invites to it, and a notification can.
- Ten `year_review_*` values join the detailed analytics report (counts and choices, no text). They follow the switch of the detailed report; see [Analytics](analytics.md).
- Every row of the correction window has an options screen. While it is open, the window waits; closing it gives the whole time back.
- Spoken Send: the steady noise of a room no longer holds the countdown back, new words do. The send waits up to 4 seconds until the recognition has heard everything that was said; if it does not get there, nothing is sent.
- Spoken Send in apps that show every chat in one text field (Slack, Discord and other Electron apps): the text is inserted, but Send is not pressed when a key or the mouse was used after the destination was chosen, or while a password field anywhere on the Mac hides the keys. Discord is recognised although macOS reports no process for it.
- Cohere: the standard Core ML decoder leaves the GPU, where it kept memory with every token. A preview without new words no longer repeats the old text as if it were new.
- The end of a word in a transcript is no longer stretched by a full stop that was recognised later. This holds on the phone too.
- "Listed apps only" for cleanup styles now does what its description says: in other apps the first dictation shortcut uses the built-in style. Until now its text came out there without on-device cleanup. The second shortcut and external providers follow the list as before, and choosing the on-device model no longer changes the list rule.
- The What's new window scrolls when it is lower than its cards. Its line "Always here in Help" is gone.

### Not taken, or only partly taken

- The parent's hard-coded English release notes and texts: Pichi's notes and catalog stay.
- The forced dark appearance of the setup.
- The rows of the meeting list in 1.6.14 (step 2) say only when a meeting began. Pichi's finished rows say again how long it was and how many people spoke, in the same line, so the rows keep their height.
- The version, release notes and links of 1.6.16.
- The card "Experimental cleanup" on Home and the badges of the parent's new cleanup model are merged and translated, but they do not appear: Pichi's build offers S1 Mini, not the parent's own models.
- The rule that moves a word by spelling in tracks with evidence, see section 4. Whether it would help as a reading rule on top of the evidence needs a measurement on scored recordings (section 12).
- The parent's drift diagnostic `MeetingTimelineDriftProbeTests`: it went with its helper. Pichi's own clock tests of that file are now `MeetingRecordingClockCoreTests`.

### Corrections on top

- A correction row closed from its options after the shared deadline left the other rows on screen without a countdown. The countdown starts again for them.
- The button that returns to the latest captions keeps an opaque circle: captions scroll behind it and the shared fill is translucent.
- "New recording" and the settings of meetings are symbols without words in the window toolbar. They have names for VoiceOver now, like the other toolbar buttons.
- The shared buttons are wider than the small ones they replace. In Russian they left no room for the note beside them on the card about text that was not inserted and in the notice about a changed microphone. A note that does not fit takes a line of its own; the cards keep the parent's width.
- The parent's shared look also fixes the width of what it is put on. On three groups of texts and buttons it made the texts run out on one line. It stands on each button now.
- The options screen of a correction was cut in Russian, and so was the widest notice about a microphone. Both show everything.
- The card about a text that was not inserted put English quotation marks around a Russian text. It uses the marks of the interface language now.
- The parent draws the shortcut keys of its setup for a dark page. Pichi's setup follows the theme, so the keys do too; the percentages of the speech models use the readable ink that their icons already had.
- Return and Escape did nothing in a pop-up, so the names of the speakers, the prompt of a style and other forms could not be saved or closed with them. The parent makes the window of a pop-up during the update of the page below, and SwiftUI then registers the keyboard shortcuts inside with that page. The window opens right after the update now; the correction itself is in step 2, whose Settings window has the same fault.
- The window that shares a slide of the year started in the language of the process. It has the interface language now.
- The parent draws the heard spellings of every dictionary row in two layouts and keeps the one that fits. With one spelling both are the same, so such a row is drawn once and the page opens sooner (section 8).
- Opening a page published answers that had not changed: Home the microphone permission and the speech model on the disk, the meetings the state of the calendar, and every page the mode of the recording indicator. Pages that stay behind the open one follow these states and were all drawn again. Each value is published only when it changes now. Pichi's `main` and the parent have the same lines, so this correction does not depend on this step.
- The parent's list of speech models takes the languages of a model from the setup, which offers two sizes of Whisper. The other sizes could be neither chosen nor removed. Every size has its languages now.
- The parent's small menus stand in a panel of their own, which the private cover does not hide. They close as soon as a profile is concealed.
- The parent keeps an opt-out from reports in the settings only, which reach the disk later than files. A file beside the reports asks for their deletion too, as Pichi did before, and stays until they are deleted.
- A download of a Cohere model that was cancelled as it ended stayed on the disk. It is removed.

## 6. The parent's code instead of Pichi's

| Pichi's code that is gone | What does it now |
| --- | --- |
| `PichiPopup.swift` | `fluidPopup` with the concealment rule inside |
| Own copy button of the command chat | `FluidCopyButton` |
| Own search fields of the command chats, the model picker, the people of a transcript and the setup's languages | `FluidSearchField` |
| Bordered fields of a provider's connection, a history correction, the summary settings and a person's name | `FluidTextField` |
| Own tab style of a meeting, segmented word priority | `FluidTabButtonStyle` |
| Own warning labels, also in cloud sync and "My voice" | `FluidWarningLabel` |
| Chips for spellings, header of the meeting page, window for an API key, provider rows, dictionary composer, list and rows | The parent's chip, back bar and toolbar, provider and dictionary pages |
| Buttons, chip and menu of the correction window, unused mode selector of the recording indicator | Shared buttons and the parent's options screen |
| System pop-up menus of the summary and the cloud page | `FluidDropdownPicker` |
| Own note about models left out of the cleanup list, own waiting in a parent test of History | The parent's note and waiting |
| Leftovers of older merges that no code needed: a paste recovery policy with its notification, the label "Research preview" of the first Splash model, small scroll bars of the feedback editors | Nothing, as in the parent |

160 catalog keys that only the removed code used are gone. Small Pichi additions to shared controls: `FluidChip.isUserData`, `FluidTextField(userData:)`, `FluidManagementSheet.isUserTitle` (a person's words are shown as written, never translated).

## 7. Tests

### Parent tests adapted

Two parent files differ from the parent and wait for the owner's approval; the table in [Upstream strategy](upstream.md) names each with its reason: `HistoryPersistenceBoundaryTests.swift` (one line) and `ReleaseHighlightsPolicyTests.swift` (the parent's own release notes and their layout). Four rows of files that the parent removed are out of that table.

Three parent tests are the parent's, unchanged, and skip in Pichi from Pichi files beside them; `Tests/skip-registry.json` gives each reason. Two are about the parent's own cleanup models (`Features/TextModels/ParentCleanupModelTests+Pichi.swift`, from step 2; one of them has a new name and new checks in the parent). The third expects that the text of a paste nobody read stays as an ordinary clipboard item (`Features/Dictation/PasteReadReceiptTests+Pichi.swift`); in Pichi it stays private, which `Tests/PrivatePasteRecoveryTests.swift` checks.

The parent folded most of its standalone tests into XCTest. Where Pichi had changed such a test only to make it compile, it went with the parent. Where it held Pichi's own assertions, they moved to Pichi XCTests or stayed as Pichi probes. The gate runs 102 standalone probes now. Three tests of the verify tool counted on the old list (more than a hundred measured probes, a registered probe that needs a window); they compare with the present list now.

### New and moved Pichi tests

| Class or probe | What it checks |
| --- | --- |
| `PichiYearReviewTests` | Every sentence, count, hour and drawing of the story in Russian; answers and invitation stay with their profile; the story closes when its year is gone |
| `AnalyticsOutboxDeliveryTests` (one more) | All counts of the story pass the upload allowlist |
| `PichiCorrectionWindowOptionsTests` | Countdown of the correction window while options are open, after a row closes, and while a profile is concealed |
| `PichiCachedPageTests` (two changes) | A pop-up about one item follows the interface language and closes without an answer when the profile is concealed |
| `PichiMeetingPageUITests` (one more) | The window toolbar offers exactly what the open meeting screen allows |
| `PichiCachedPageTests` (one more) | A question asked inside a pop-up stands over it, survives Escape and a click beside the pop-up, and goes away with a concealed profile |
| `PichiAccountPageLayoutTests` | The account page and the brand settings keep to the width they are given |
| `PichiCorrectionWindowLookTests` | Every option of a correction shows its whole Russian name, and the chosen number of corrections stands out |
| `PichiTurnBoundaryEvidenceTests` | A word with evidence of its speaker, or in a track with one, stays with that speaker; rows without evidence follow the sentence as in the parent |
| `PichiReleaseHighlightsTests` (one more) | The bundled notes fit their window in both languages and appearances, with and without pictures, and scroll in a lower one |
| `DictationContextSecureInputTests` (one more) | Spoken Send forgets what it saw once a password field had the focus |
| `PichiRussianPagesTests` (two more) | The note about cleanup models left out of the list is a Russian sentence for one model and for several; the windows for a new provider and about what the app collects have no English text |
| `PichiNoticeCardsTests` | Every card about text that was not inserted and every notice about a microphone shows its whole note and its buttons, in Russian and English; the card quotes the text the way the language does |
| `PichiOnboardingLightTests` (one more) | The shortcut keys of the setup stand out from the page in both themes |
| `PichiPopUpKeysTests` (from step 2) | Return and Escape reach the buttons of a pop-up and stay out of the page below |
| `PichiAccountPageStatesTests` | The account page through every state: signing in, cancelling, signed in, an ended session, signing out |
| `PichiRussianPagesTests` (more) | Every window, pop-up, drop-down and page state of this step has no English text in the Russian interface, among them the correction of a word before it is saved and the shared slide of the year |
| `PichiHomeVisitTests` | A visit to Home asks for the microphone and the speech model again and puts a wrong answer right, but the same answers, and the same mode of the recording indicator, publish nothing |
| `PichiMeetingCalendarUITests` (one more) | The same access and calendars publish nothing; a new calendar and access taken away do |
| `PichiDictionaryHomeRowTests` (one more) | The only heard spelling of a word stands on its row |
| `PichiMeetingSummaryPanelTests` | The summary with sources refuses an address outside this Mac, and a saved summary stays while the next attempt runs, is cancelled and fails |
| `PichiMutedIndicatorTests` | Pichi's muted state of the recording indicator, moved out of the parent's file, which is the parent's again |
| `PichiHistoryWordCorrectionTests`, `PichiHistoryLegacyReplayTests`, `PichiDictionaryArchiveDamageTests`, `PichiDictionaryReplacementSpansTests` | Pichi's assertions from removed standalone tests of History and the dictionary |
| `ProviderEnhancementOptionsTests`, `PrivateAIIdleUnloadTests`, `DictationDefaultProviderTests`, `CommandSessionDraftsTests`, `PichiOnboardingSetupProfileTests`, `PichiReleaseHighlightsPolicyTests` | The same for text models, commands, setup and release notes |
| `MeetingSpeechActivityDetectorTests`, `MeetingLiveReplayTests`, `MeetingNemotronRealModelSmokeTests`, `MeetingRecordingClockCoreTests`, `RuntimeBuildProvenanceTests` | The same for meetings and stored builds |
| `run_private_paste_recovery_tests.sh`, `run_history_date_operators_tests.sh`, `run_typing_focus_identity_tests.py`, `run_dictionary_correction_timing_tests.py` | Pichi's part of removed probes. The focus probe also checks that keys pressed after the destination was chosen keep the text and withhold Send |

Code without a test of its own now, because only removed standalone tests covered it: `ForegroundAppOverride`, `DictionaryShortcutTestState`, `UpdateTerminationScheduler`, the wording of the cards after a failed insertion, `PreservedPasteboardSnapshot` (not used by the app).

## 8. Checks run

Each result belongs to its revision.

| Revision | Check | Result |
| --- | --- | --- |
| `a369af17d` | Type check of the macOS app and its tests, of the iPhone and iPad app and its tests; setup of all probes; the 8 probes whose sources the merge touches; project settings, localization | Passed |
| `cec1864ca` | The same type checks (747 and 379 macOS files); the probes of analytics and statistics | Passed |
| `6e4947389` | The same type checks (729 and 381 macOS files, 288 and 42 for iPhone and iPad); setup of 95 probes; the 13 probes whose sources the merge touches | Passed |
| `9bc9b1363` | The same type checks (729 and 383; 289 and 43); setup of 95 probes; `dictionary_correction_timing`; project settings, mobile project, localization (5090 keys, 38 plural entries) | Passed |
| `9bc9b1363` | Build of the macOS app and its tests with Xcode | Passed |
| `147e44b3e` | Type check of what changed and of the iPhone and iPad app; the probes `ui_contrast`, `meeting_summary_evidence`, `private_panel_concealment`, `native_window_appearance`, `command_ui_localization` | Passed |
| Every parent file up to `9cfed1e0c` | Each line the parent added or removed, compared with the merged file by a script | 257 of 354 files hold the parent's change as it is; the others were read, and their differences are the ones of section 4 |
| `147e44b3e` | The 80 XCTest classes that the first three merges touch, 1055 tests | 1042 passed, 8 skipped, 5 failed. Two asked a private profile for the right to use a folder that the test had named, one found two toolbar buttons without a name, one expected matching by pronunciation before any word has a saved one: fixed in `aca768d93` and `f6adffe3e`. The fifth is the order effect of section 12 |
| `147e44b3e`, `aca768d93` | 78 pictures of the main pages, 115 of the app's own windows, in Russian, light and dark, with invented data, also with the Sber and Alfa brands | Looked at one by one. Four display defects, fixed in `c9650d900` |
| `f6adffe3e` | Type check of the iPhone and iPad app, its module and its tests | Passed |
| `c9650d900` | The seven classes that these corrections touch, 33 tests | 32 passed. The failed one was new and measured a notice while it was still growing; it waits now |
| `c9650d900` | 61 more pictures: words of the dictionary, a meeting, the setup, notices over other apps, both brands | Looked at. Three small defects, fixed in `082148c8b` and `fc56b5c2d` |
| `c9650d900` | What all 95 probes with a build compile, with the type checker; four of them for real | Two did not know the shared controls, fixed in `60c9b288a`; the rest passed |
| `fc56b5c2d` | Type check of the changed files; seven probes; localization, project settings, mobile project, skip policy | Passed |
| `3139740da`, the merge of `683edfa3e` | Type check of the macOS app (732 files), its module and all 387 test files; of the iPhone and iPad app (289), its module and its 43 test files | Passed |
| `3139740da` | Setup of 95 probes; the 18 probes whose sources the merge touches, with the type checker; `meeting_session_store_checkpoint`, `typing_focus_identity`, `private_capture_feedback`, `private_panel_concealment` for real | Two lacked the parent's new monitors, which they have now; all passed |
| `3139740da` | Each line of the parent's last commit compared with the merged file | 34 of 45 files hold it as it is; the others were read |
| `3139740da` | The 36 XCTest classes that this merge touches, 875 tests | 869 passed, 3 skipped, 3 failed. One expects no label on the first Splash model, which an older merge had kept: fixed in `6fa19f26a`. Two found an invented dictionary that earlier pictures had left in the shared settings of the test program; it is gone, and the picture script cleans up after itself |
| `3139740da` | 27 more pictures: Home, the model pages, What's new whole and in a low window, the account page, notices over other apps | Looked at. English quotation marks around a Russian text, fixed in `6fa19f26a` |
| `6fa19f26a` | Every line that the parent wrote and has since removed, but this branch still has: 368 lines in 71 files | Read. Four were leftovers of older merges and are gone; the rest are Pichi's own differences |
| `6fa19f26a` | Type check of the changed files; `private_capture_feedback`, `typing_focus_identity`; localization, project settings, mobile project, skip policy | Passed |
| `6fa19f26a` | The iPhone and iPad part of the gate | 549 tests: 501 passed, 48 skipped by the registry, 0 failed. The pictures it keeps (captions, kiosk recording, privacy switch) were looked at |
| `6fa19f26a` | All standalone probes | 102 of 102 passed |
| `df0e18a9a` | Repository checks, first try | Three tests of the verify tool failed, see section 7; fixed in `ade5e5168` |
| `5d35d72fc` | Type check of the macOS module (732 files) and all 389 test files; probe setups and timings, project settings, mobile project, localization, skip policy | Passed. After `6fa19f26a` only Mac tests, tests of the tool and documents changed, so the iPhone, iPad and probe results above hold |
| `e17eff6fe` | The macOS XCTest part of L1 through the gate, with the share of tested changed lines | 7 tests failed: the names editor took no Return and no Escape (section 5), four had to follow the pop-ups and drawn controls of this step, two counted on the speech model that an earlier run had left in the shared settings. One skip had no reason in the registry, and 67.9 percent of the changed lines were tested. All answered since |
| `5cc1b0472`, the merge of step 2 at `91ecd71b6` | Type check of the macOS app (733 files), its module and all 411 test files; project settings, mobile project, localization (5091 keys, 38 plural entries), skip policy | Passed |
| `5cc1b0472`, `66b8a85e8` | The classes that this merge touches, with the tests of the new states | The names editor and one drop-down of the prompt editor failed until the next row; the rest passed |
| `faf0736b2` | The 17 classes that open a pop-up, a sheet or a drop-down, 172 tests | Passed, with 122 pictures. 81.6 percent of the lines this step changes are tested |
| `ba2be6886`, the merge of step 2 at `fce1cb32f` | Type check of the macOS module and of every file the merge touches | Passed |
| `55cadde62` | The iPhone and iPad part of the gate | 549 tests: 501 passed, 48 skipped by the registry, 0 failed |
| `55cadde62` | All standalone probes | 102 of 102 passed |
| `3d1ffd042`, that code with a newer report | The whole macOS XCTest part of L1 through the gate, on a Mac in use | 5585 tests: 5507 passed, 76 skipped by the registry, 2 failed. 56 tests with real models passed, and 81.4 percent of the lines this step changes are tested. Both failures are hurried tests, not defects of the app: a new meetings page clears its last message while it looks for microphones, also the one the test had just caused, and one click of many opened no menu. Both ask a second time now (`061067fc9` and the merge after it) |
| `e06b8150e`, `672c388be` | Type check of the changed files; project settings, mobile project, localization, skip policy | Passed |
| `672c388be` | Type check of the macOS app (733 files) without `DEBUG`, as a release build compiles it | Passed |
| `e06b8150e`, `672c388be` | The five classes changed after that run: errors and crashes in the reports, events of the meetings page, both classes of the meeting summary, the Russian pages. 57 tests | Passed. In the first try the new test of the summary panel had invented a meeting without a recording |
| `bb0d55dd9` against `main` at `560e6e63a` | How long the main thread works after the click that opens a page, with the same temporary test on both, in a Debug build with invented data: twice with 300 dictations and 200 meetings, once with 3000 and 800. Rounds with the same data differ by 8 ms at most, the meetings on `main` by up to 23 | Faster by 5 to 50 ms: statistics (220 ms instead of 240), models (197 instead of 238), settings, one meeting (354 instead of 392) and the way back to the list. The same: files (92 and 89). Slower by 25 to 40 ms, the meetings with the large data by 55: Home (229 instead of 199), the meetings (155 instead of 117), the dictionary (109 instead of 81), the history (131 instead of 105). The first opening after a start takes less work on Home, the meetings and settings. Statistics takes more while the cover of Year in Review plays its 4.2 seconds, once |
| `35299f367` | The classes of the dictionary page and of its words, 105 tests | 102 passed, 3 skipped |
| `3f1e464a7` | The 24 classes that use the calendar, the recording indicator or a visit to Home, 515 tests | 510 passed, 5 skipped |
| `3f1e464a7` | The six probes whose sources these corrections touch: onboarding, capture feedback and admission, settings backup, Local API lease, typing focus | Passed |
| `3f1e464a7` against `main` at `560e6e63a` | The same measurement with the smaller data after the four corrections of section 2, one run each, one after the other | No page opens slower than on `main` now. Home 126 ms (`main` 207), the meetings 103 (126), files 82 (92), the dictionary 84 (80), the history 97 (109), statistics 210 (236), models 187 (239), settings 114 (126), one meeting 363 (415), back to the list 129 (155) |
| `60c72ff85`, with `main` 0.8.0, pull request 292 and the aligned Home page | 15 classes that the merge touches, 297 tests; 134 pictures of the windows in Russian | 288 passed, 8 skipped, 1 failed: it expected a sheet where the new look opens a pop-up, answered in `95776a871`. The pictures of Home, the meetings and the settings of AI agents were looked at, and What's new of 0.9.0 at `95776a871` |
| `b79eb14e4`, with the steadier checks and the meeting rating of pull request 286 | The whole macOS XCTest part of L1 through the gate, on a Mac in use | 6059 tests: 5982 passed, 76 skipped by the registry, 1 failed. The 4 tests with real models passed, and 85.3 percent of the lines changed against `main` are tested. The failed one opened the workspace menu before the page had switched it on; it waits for the menu since `7f6c49cf2` and passed six times in a row |
| `aa5022270` | The classes of the meeting list, of the calendar above it and of the speakers a reader sees, 28 tests | Passed. Without the change the new test of the page fails, as it should |
| `aa5022270` | 46 pictures with invented data, in Russian, light and dark: the main window at 1180 x 780 on every page, an open meeting and its summary, the parts of Speech & AI, four parts of Settings | Looked at one by one, nothing to correct |
| `14cd34b61`, after the review of the pull request | The class with the pop-ups and menus of a concealed profile, 9 tests | Passed |
| `faba32f75`, after its second round | 10 classes of the reports, the speech models and the settings backup, 118 tests, and three probes: analytics of private profiles, refresh after a settings backup, contrast | 117 passed, 1 skipped; the probes passed |

## 9. Independent review

One independent reader, another model that had not worked on the merge, read the branch at `147e44b3e` without running anything and found no defect. It read Command Mode and File Transcription only lightly and could not check at run time a question that opens inside the settings pop-up; `testAQuestionInsideAPopupStandsOverItAndGoesWithIt` checks that now. The merge of `683edfa3e` came later: its author read every place where the merged code differs from both sides once more, nobody else did.

## 10. Not verified

- The app in a person's hands. The pages were looked at as pictures (section 8); nobody has worked with the running app yet.
- A signed build, a real iPhone or iPad, and an update of an installed copy.
- How fast the pages open in a release build with a person's own data. Section 8 compares Debug builds with invented data.
- Spoken Send in Slack and Discord themselves, and the memory of the Cohere decoder over many dictations. Their rules have the parent's tests.
- Real services and models, and the notification of Year in Review from the system.
- The wiring that closes the story when a profile is concealed, in `ContentView` and `PrivateProfileSources`, was checked by reading; the invitation itself has tests.

## 11. Open owner decisions

| Question | Recommendation |
| --- | --- |
| Two parent test files differ (section 7) | Approve; each names a rule of Pichi: the history of one profile, Pichi's own release notes |
| Year in Review is open from 15 December to 14 January, so it appears with the first release of this step if that comes in season. Ten counts about it join the detailed analytics report | Take it as the parent has it; the detailed report has its own switch |
| "Save complete dictation audio with accepted corrections" is off by default, and its switch has not been on any page since PR 183. The parent has removed that page. The setting, its archive and their tests are still there | Decide apart from this step: a switch in Settings, Experimental, or the archive goes |
| The open questions of [step 2](upstream-sync-882cbcae6.md) | Unchanged |

## 12. Follow-ups

- The parent's rule that moves a word by spelling and pauses could help as a reading rule on top of Pichi's evidence of who was heard. It needs a measurement on the recordings whose speakers a person has marked.
- The parent's test `testDisablingFluidMeetDuringModelPreparationDoesNotStartCapture` fails when a test with a real speech model ran before it in the same process. The gate runs those tests apart.
- The samples of the window "What Fluid Intelligence can do" and of the practice step of the setup are English in the Russian interface, as they were before this step.
- Interface tests of other branches that press the old meeting header, the segmented word priority or the old provider rows need the names of the new controls.
- After a change of the interface language, five older sheets keep the old one until the app starts again, because macOS gives the content of a sheet the language of the process. They are in `MeetingSessionCanvases.swift`, `CustomDictionaryView.swift`, `DesktopCloudPublicationView.swift`, `PichiSurveyPromptView.swift` and `HistoryTextComparisonView.swift`. The pop-ups of this step follow the change at once.

## 13. Divergence from the parent

Swift files that exist in the parent, compared with the parent revision of the time:

| | Parent files | Files that differ | Lines Pichi adds | Parent lines missing |
| --- | --- | --- | --- | --- |
| Sources, step 2 against `882cbcae6` | 484 | 332 | 38 920 | 12 325 |
| Sources, this branch against `683edfa3e` | 465 | 333 | 38 643 | 12 095 |
| Tests, step 2 against `882cbcae6` | 201 | 100 | 29 915 | 1 333 |
| Tests, this branch against `683edfa3e` | 124 | 69 | 27 034 | 1 096 |

The parent removed 19 source files and 77 test files more than it added.
