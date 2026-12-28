import AppKit
@testable import FluidVoice_Debug
import SwiftUI
import XCTest

@MainActor
final class MeetingRecordingSourceTests: XCTestCase {
    private let zoom = MeetingApplicationIdentity(bundleIdentifier: "zoom", processID: 42, displayName: "Zoom")
    private let browser = MeetingApplicationIdentity(bundleIdentifier: "browser", processID: 43, displayName: "Browser")
    private let mic = MeetingMicrophoneIdentity(captureDeviceID: "mic", coreAudioUID: "mic", displayName: "Microphone")
    private var originalFeature = false
    private var originalRecentApplication: MeetingApplicationIdentity?

    private var originalRecordingDefaults: MeetingRecordingDefaults?

    override func setUp() {
        super.setUp()
        self.originalFeature = SettingsStore.shared.fluidMeetEnabled
        self.originalRecentApplication = SettingsStore.shared.meetingRecentApplication
        self.originalRecordingDefaults = SettingsStore.shared.meetingRecordingDefaults
        SettingsStore.shared.meetingRecentApplication = nil
        SettingsStore.shared.fluidMeetEnabled = true
    }

    override func tearDown() {
        SettingsStore.shared.fluidMeetEnabled = self.originalFeature
        SettingsStore.shared.meetingRecentApplication = self.originalRecentApplication
        if let defaults = self.originalRecordingDefaults { SettingsStore.shared.meetingRecordingDefaults = defaults }
        super.tearDown()
    }

    private func selectedAppDefaults() -> MeetingRecordingDefaults {
        var defaults = MeetingRecordingDefaults.unconfigured
        defaults.mode = .onlineCall
        defaults.applicationAudioScope = .selectedApplication
        return defaults
    }

    private func snapshot() -> MeetingRecordingSourceSnapshot {
        MeetingRecordingSourceSnapshot(
            defaults: self.selectedAppDefaults(),
            applications: [self.zoom, self.browser],
            microphones: MeetingMicrophoneCatalogSnapshot(identities: [self.mic], defaultCoreAudioUID: "mic"),
            selectedApplication: self.zoom,
            selectedMicrophoneID: "mic"
        )
    }

    func testWindowVideoRequiresANewChoiceInTheCurrentProfileAndCannotBeRestored() async throws {
        let snapshot = self.snapshot()
        func choice(processID: Int32, generation: UUID) -> MeetingVideoWindow {
            MeetingVideoWindow(
                id: 17,
                processID: processID,
                bundleID: "zoom",
                application: "Synthetic",
                title: "Synthetic private title",
                generation: generation
            )
        }
        let window = choice(processID: 42, generation: snapshot.profile.generation)
        let defaults = SettingsStore.shared.meetingRecordingDefaults
        var requests: [MeetingCaptureConfiguration] = []
        let controller = MeetingRecordingSourcePromptController(showsPanel: false, load: { _ in snapshot }, start: { selection in
            requests.append(try selection.configuration(applications: selection.applications, microphones: selection.microphones.identities))
        })
        controller.handleShortcut()
        await self.waitUntil { controller.canConfirm }
        XCTAssertNil(controller.snapshot?.windowVideo)
        controller.selectWindowVideo(choice(processID: 42, generation: UUID()))
        XCTAssertNil(controller.snapshot?.windowVideo)
        controller.selectWindowVideo(choice(processID: 41, generation: window.generation))
        XCTAssertNil(controller.snapshot?.windowVideo)
        controller.selectWindowVideo(window)
        XCTAssertEqual(controller.snapshot?.windowVideo, window)
        controller.cancel()
        XCTAssertTrue(requests.isEmpty)
        controller.handleShortcut()
        await self.waitUntil { controller.canConfirm }
        XCTAssertNil(controller.snapshot?.windowVideo)
        controller.selectWindowVideo(window)
        controller.confirm()
        await self.waitUntil { !controller.isPresented }
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(request.windowVideo, window)
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(SettingsStore.shared.meetingRecordingDefaults, defaults)
        let saved = try JSONEncoder().encode(request)
        XCTAssertFalse(try XCTUnwrap(String(data: saved, encoding: .utf8)).contains(window.title))
        XCTAssertNil(try JSONDecoder().decode(MeetingCaptureConfiguration.self, from: saved).windowVideo)
        var prohibited = snapshot
        prohibited.windowVideo = window
        prohibited.audioStorageMode = .memoryOnly
        XCTAssertNil(try prohibited.configuration(applications: snapshot.applications, microphones: [self.mic]).windowVideo)
    }

    func testSourceChangesAndRefreshSelectTheFrozenTopologyPolicy() async throws {
        let suite = "SourceTopologyPolicy.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults, initializeDesktop: false)
        for model: SettingsStore.SpeechModel in [.gigaam, .parakeetTDT, .whisperTiny] {
            settings.selectedSpeechModel = model
            var loaded = self.snapshot()
            loaded.defaults.mode = .inRoom
            loaded.defaults.languageCode = "ru"
            loaded.selectedApplication = nil
            loaded.inRoomSpeakerProcessingMode = settings.meetingSpeakerProcessingMode(for: .inRoom)
            loaded.onlineCallSpeakerProcessingMode = settings.meetingSpeakerProcessingMode(for: .onlineCall)
            loaded.audioStorageMode = .retainedFiles
            loaded.piiRedactionEnabled = true
            let profile = loaded.profile
            let descriptor = try XCTUnwrap(PichiMeetingProviderFactory.registeredBackendDescriptor(for: model.rawValue))
            func assertPolicy(_ snapshot: MeetingRecordingSourceSnapshot?, mode: MeetingCaptureMode) throws {
                let snapshot = try XCTUnwrap(snapshot)
                let configuration = try snapshot.configuration(applications: loaded.applications, microphones: [self.mic])
                XCTAssertEqual(configuration.mode, mode)
                XCTAssertEqual(configuration.effectiveSpeakerProcessingMode, .streaming)
                XCTAssertEqual(configuration.audioStorageMode, .retainedFiles)
                XCTAssertEqual(configuration.piiRedactionEnabled, true)
                XCTAssertEqual(configuration.languageCode, "ru")
                XCTAssertEqual(snapshot.profile, profile)
                let final = MeetingFinalProcessingConfiguration(asrModel: model.rawValue, languageCode: "ru",
                    speakerProcessingMode: configuration.effectiveSpeakerProcessingMode)
                XCTAssertNoThrow(try descriptor.validateSpeakerProcessingMode(configuration: final, mode: mode))
            }
            try assertPolicy(loaded, mode: .inRoom)
            let controller = MeetingRecordingSourcePromptController(showsPanel: false, load: { _ in loaded }, start: { _ in
                XCTFail("Source discovery must not start capture")
            })
            controller.handleShortcut()
            await self.waitUntil { !controller.isLoading }
            controller.selectApplication(self.browser)
            try assertPolicy(controller.snapshot, mode: .onlineCall)
            controller.refresh()
            await self.waitUntil { !controller.isLoading }
            try assertPolicy(controller.snapshot, mode: .onlineCall)
            XCTAssertEqual(controller.snapshot?.selectedApplication, self.browser)
            controller.selectApplication(nil)
            try assertPolicy(controller.snapshot, mode: .inRoom)
            controller.refresh()
            await self.waitUntil { !controller.isLoading }
            try assertPolicy(controller.snapshot, mode: .inRoom)
            controller.selectSystemAudio()
            try assertPolicy(controller.snapshot, mode: .onlineCall)
            controller.refresh()
            await self.waitUntil { !controller.isLoading }
            try assertPolicy(controller.snapshot, mode: .onlineCall)
            XCTAssertEqual(controller.snapshot?.defaults.effectiveApplicationAudioScope, .systemAudio)
            controller.cancel()
            try await controller.prepareForPrivateProfileTransition()
        }
        XCTAssertNil(defaults.object(forKey: SettingsStore.Keys.meetingSpeakerProcessingMode))
    }

    func testSourceSnapshotUsesLivePolicyDespiteLegacyPreferencesAndPreservesLanguageFallback() throws {
        let suite = "SourceExplicitPolicy.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults, initializeDesktop: false)
        settings.selectedSpeechModel = .gigaam
        for preference: MeetingSpeakerProcessingMode in [.afterRecording, .streaming] {
            settings.meetingSpeakerProcessingMode = preference
            var snapshot = self.snapshot()
            snapshot.inRoomSpeakerProcessingMode = settings.meetingSpeakerProcessingMode(for: .inRoom)
            snapshot.onlineCallSpeakerProcessingMode = settings.meetingSpeakerProcessingMode(for: .onlineCall)
            // A later preference change cannot alter either policy in an existing snapshot.
            settings.meetingSpeakerProcessingMode = preference == .streaming ? .afterRecording : .streaming
            for mode in MeetingCaptureMode.allCases {
                snapshot.defaults.mode = mode
                let configuration = try snapshot.configuration(applications: snapshot.applications, microphones: [self.mic])
                XCTAssertEqual(configuration.effectiveSpeakerProcessingMode, .streaming)
                XCTAssertEqual(configuration.languageCode, MeetingFinalProcessingConfiguration.defaultLanguageCode)
            }
        }
    }

    func testResolvedRecordingSourcesFreezeCurrentPreferencesWithoutChangingCaptureIdentity() throws {
        let suite = "ResolvedRecordingPolicy.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults, initializeDesktop: false)
        settings.selectedSpeechModel = .gigaam
        for mode in MeetingCaptureMode.allCases {
            let selected = MeetingCaptureConfiguration(mode: mode, title: "Synthetic source", languageCode: "ru",
                platform: mode == .onlineCall ? .init(identifier: "zoom", displayName: "Zoom") : nil,
                application: mode == .onlineCall ? self.zoom : nil,
                applicationAudioScope: mode == .onlineCall ? .selectedApplication : nil,
                microphone: self.mic, chunkDuration: 180, timestampDefaultTitle: true,
                transcriptionBackendID: "synthetic-explicit-backend", requiresEncryptedPersistence: true)
            for saveAudio in [false, true] {
                for labels in [false, true] {
                    for preference: MeetingSpeakerProcessingMode in [.afterRecording, .streaming] {
                        for privacy in [false, true] {
                            settings.meetingSaveAudio = saveAudio
                            defaults.set(labels, forKey: SettingsStore.Keys.meetingSpeakerLabelsEnabled)
                            settings.meetingSpeakerProcessingMode = preference
                            settings.meetingPIIRedactionEnabled = privacy
                            let configured = settings.applyingMeetingRecordingPreferences(to: selected)
                            XCTAssertEqual(configured.audioStorageMode, saveAudio ? .retainedFiles : .memoryOnly)
                            XCTAssertEqual(configured.speakerLabelsEnabled, true, "The Mac offers no way to turn the speakers off")
                            XCTAssertEqual(configured.speakerProcessingMode, .streaming)
                            XCTAssertEqual(configured.piiRedactionEnabled, privacy)
                            var identity = configured
                            identity.audioStorageMode = selected.audioStorageMode
                            identity.speakerLabelsEnabled = selected.speakerLabelsEnabled
                            identity.speakerProcessingMode = selected.speakerProcessingMode
                            identity.piiRedactionEnabled = selected.piiRedactionEnabled
                            XCTAssertEqual(identity, selected, "Resolved sources, title, language, backend, chunk size and encryption requirement must remain exact")
                            // Construction has finished before the asynchronous capture attempt.
                            settings.meetingSaveAudio = !saveAudio
                            defaults.set(!labels, forKey: SettingsStore.Keys.meetingSpeakerLabelsEnabled)
                            settings.meetingSpeakerProcessingMode = preference == .streaming ? .afterRecording : .streaming
                            settings.meetingPIIRedactionEnabled = !privacy
                            XCTAssertEqual(configured.audioStorageMode, saveAudio ? .retainedFiles : .memoryOnly)
                            XCTAssertEqual(configured.speakerLabelsEnabled, true, "The Mac offers no way to turn the speakers off")
                            XCTAssertEqual(configured.piiRedactionEnabled, privacy)
                            XCTAssertEqual(configured.speakerProcessingMode, .streaming)
                        }
                    }
                }
            }
            defaults.removeObject(forKey: SettingsStore.Keys.meetingSpeakerProcessingMode)
            let automatic = settings.applyingMeetingRecordingPreferences(to: selected)
            XCTAssertEqual(automatic.effectiveSpeakerProcessingMode, .streaming,
                "The current supported backend default must reach each actual source topology")
            XCTAssertNil(defaults.object(forKey: SettingsStore.Keys.meetingSpeakerProcessingMode),
                "Applying a default must not write a new user choice")
        }
    }

    func testInstalledPickerAppsStayVisibleWithoutBecomingCaptureTargets() {
        let chrome = MeetingApplicationIdentity(bundleIdentifier: "com.google.Chrome", processID: 100, displayName: "Chrome")
        let entries = MeetingAppPickerEntry.entries(applications: [chrome], installed: [
            .init(bundleIdentifier: "com.google.Chrome", displayName: "Chrome", isRunning: true),
            .init(bundleIdentifier: "com.apple.Safari", displayName: "Safari"),
            .init(bundleIdentifier: "com.apple.iChat", displayName: "Messages", isRunning: true),
            .init(bundleIdentifier: "com.apple.Safari", displayName: "Safari duplicate"),
        ])
        XCTAssertEqual(entries.count, 3)
        XCTAssertEqual(entries[0].application, chrome)
        XCTAssertNil(entries[1].application)
        XCTAssertEqual(entries[1].unavailableLabel, "Safari · \(AppLocalization.text("Not running"))")
        XCTAssertNil(entries[2].application)
        XCTAssertEqual(entries[2].unavailableLabel, "Messages · \(AppLocalization.text("Not available"))")
        XCTAssertFalse(entries.contains { $0.bundleIdentifier == "us.zoom.xos" }, "never invent an uninstalled app")
        XCTAssertTrue(MeetingAppPickerEntry.entries(applications: [], installed: []).isEmpty)
    }

    func testPickerGroupsRunningProcessesByApp() {
        let first = MeetingApplicationIdentity(bundleIdentifier: "browser", processID: 1, displayName: "Browser")
        let second = MeetingApplicationIdentity(bundleIdentifier: "browser", processID: 2, displayName: "Browser")
        let entries = MeetingAppPickerEntry.entries(applications: MeetingRecordingSourceResolver.applicationChoices(from: [first, second]), installed: [])
        XCTAssertEqual(entries.first?.application?.capturesAllInstances, true)
        XCTAssertEqual(Set(entries.map(\.id)).count, 1)
    }

    func testMicrophoneLabelWhenNoDevicesAreAvailable() {
        var snapshot = self.snapshot()
        snapshot.microphones = MeetingMicrophoneCatalogSnapshot(identities: [], defaultCoreAudioUID: nil)
        snapshot.selectedMicrophoneID = nil
        XCTAssertEqual(snapshot.microphoneSelectionLabel, AppLocalization.text("No microphone available"))
    }

    func testDraftRestoresManualSourceWithoutPersistingAutomaticSuggestions() {
        var defaults = self.selectedAppDefaults()
        defaults.isConfigured = true
        defaults.applicationBundleIdentifier = "browser"
        let saved = MeetingTranscriptionSetupDraft(defaults: defaults, autoDetectEnabled: true, browserDetectionEnabled: true, fallbackLanguageCode: "en")
        XCTAssertFalse(saved.usesAutomaticApplication)
        XCTAssertEqual(saved.selectedApplicationBundleIdentifier, "browser")
        XCTAssertNil(saved.selectedApplicationID, "A saved bundle must resolve against current processes")
        var editing = saved
        editing.usesAutomaticApplication = true
        editing.selectedApplicationBundleIdentifier = nil
        XCTAssertFalse(saved.usesAutomaticApplication, "Cancelling can restore the untouched draft")
        XCTAssertEqual(defaults.applicationBundleIdentifier, "browser")
        defaults.isConfigured = false
        XCTAssertTrue(MeetingTranscriptionSetupDraft(defaults: defaults, autoDetectEnabled: true, browserDetectionEnabled: true, fallbackLanguageCode: "en").usesAutomaticApplication)
    }

    func testAutomaticPrefersDetectedCallThenExactForegroundApp() {
        let defaults = self.selectedAppDefaults()
        let target = MeetingAutoDetector.ResolvedTarget(bundleIdentifier: "zoom", pid: 42, windowID: 7)
        XCTAssertNil(MeetingRecordingSourceSnapshot.suggestedApplication(defaults: .unconfigured, target: target, foreground: self.browser, applications: [self.zoom, self.browser]))
        let detected = MeetingRecordingSourceSnapshot.suggestedApplication(defaults: defaults, target: target, foreground: self.browser, applications: [self.zoom, self.browser])
        XCTAssertEqual(detected?.processID, self.zoom.processID)
        XCTAssertEqual(detected?.windowID, 7)
        let foreground = MeetingApplicationIdentity(bundleIdentifier: "com.google.Chrome", processID: 44, displayName: "Chrome")
        XCTAssertEqual(MeetingRecordingSourceSnapshot.suggestedApplication(defaults: defaults, target: nil, foreground: foreground, applications: [self.zoom, foreground]), foreground)
        XCTAssertNil(MeetingRecordingSourceSnapshot.suggestedApplication(defaults: defaults, target: nil, foreground: nil, applications: [self.zoom]))
        var restarted = foreground
        restarted.processID = 99
        XCTAssertNil(MeetingRecordingSourceSnapshot.suggestedApplication(defaults: defaults, target: nil, foreground: foreground, applications: [restarted]))
        let unsupported = MeetingApplicationIdentity(bundleIdentifier: "synthetic.unsupported", processID: 45, displayName: "Unsupported")
        XCTAssertNil(MeetingRecordingSourceSnapshot.suggestedApplication(defaults: defaults, target: nil, foreground: unsupported, applications: [unsupported]))
    }

    func testInPersonSettingsKeepTheRememberedAppWithoutRunningApplications() throws {
        var defaults = self.selectedAppDefaults()
        defaults.isConfigured = true
        defaults.applicationBundleIdentifier = self.browser.bundleIdentifier
        defaults.applicationDisplayName = self.browser.displayName
        defaults.microphoneCaptureDeviceID = "chosen-mic"
        defaults.languageCode = "fr"
        var draft = MeetingTranscriptionSetupDraft(defaults: defaults, autoDetectEnabled: true, browserDetectionEnabled: true, fallbackLanguageCode: "en")
        draft.mode = .inRoom
        let inPerson = draft.applyingSource(to: defaults, application: nil)
        XCTAssertEqual(inPerson.mode, .inRoom)
        XCTAssertEqual(inPerson.applicationBundleIdentifier, self.browser.bundleIdentifier)
        XCTAssertEqual(inPerson.applicationDisplayName, self.browser.displayName)
        XCTAssertEqual(inPerson.microphoneCaptureDeviceID, "chosen-mic")
        XCTAssertEqual(inPerson.languageCode, "fr")
        XCTAssertEqual(inPerson.applicationAudioScope, .selectedApplication)
        let admittedDefaults = try draft.recordingDefaults(microphone: self.mic, applications: [])
        XCTAssertNil(admittedDefaults.applicationBundleIdentifier)
        XCTAssertNil(admittedDefaults.applicationAudioScope)
        XCTAssertNil(try MeetingRecordingSourceResolver.resolve(
            mode: .inRoom, source: MeetingRecordingSource(defaults: inPerson),
            applicationAudioScope: inPerson.effectiveApplicationAudioScope,
            target: nil, applications: []
        ), "Remembered online preferences must never broaden in-room capture")

        var reopened = MeetingTranscriptionSetupDraft(defaults: inPerson, autoDetectEnabled: true, browserDetectionEnabled: true, fallbackLanguageCode: "en")
        let saved = reopened.applyingSource(to: inPerson, application: nil)
        XCTAssertEqual(saved.applicationBundleIdentifier, self.browser.bundleIdentifier)
        XCTAssertEqual(saved.applicationDisplayName, self.browser.displayName)
        reopened.mode = .onlineCall
        XCTAssertEqual(MeetingRecordingSourceSnapshot.suggestedApplication(defaults: reopened.applyingSource(to: saved, application: nil), target: nil, foreground: nil, applications: [self.browser]), self.browser)

        let changed = reopened.applyingSource(to: saved, application: self.zoom)
        XCTAssertEqual(changed.applicationBundleIdentifier, self.zoom.bundleIdentifier)
        XCTAssertEqual(changed.applicationDisplayName, self.zoom.displayName)
        reopened.usesAutomaticApplication = true
        let automatic = reopened.applyingSource(to: changed, application: self.zoom)
        XCTAssertNil(automatic.applicationBundleIdentifier, "An explicit Automatic choice must still clear the saved app")
        XCTAssertNil(automatic.applicationDisplayName)
    }

    func testSavedChoiceWinsAndMissingSavedAppCannotBecomeAnotherSource() {
        var defaults = self.selectedAppDefaults()
        defaults.isConfigured = true
        defaults.applicationBundleIdentifier = "browser"
        let target = MeetingAutoDetector.ResolvedTarget(bundleIdentifier: "zoom", pid: 42, windowID: nil)
        XCTAssertEqual(MeetingRecordingSourceSnapshot.suggestedApplication(defaults: defaults, target: target, foreground: self.zoom, applications: [self.zoom, self.browser]), self.browser)
        XCTAssertNil(MeetingRecordingSourceSnapshot.suggestedApplication(defaults: defaults, target: target, foreground: self.zoom, applications: [self.zoom]))
        var duplicate = self.browser
        duplicate.processID = 99
        XCTAssertNil(MeetingRecordingSourceSnapshot.suggestedApplication(defaults: defaults, target: nil, foreground: self.zoom, applications: [self.browser, duplicate]), "A legacy saved bundle must not authorize multiple processes")
        defaults.applicationCapturesAllInstances = true
        XCTAssertEqual(MeetingRecordingSourceSnapshot.suggestedApplication(defaults: defaults, target: nil, foreground: self.zoom, applications: [self.browser, duplicate])?.capturesAllInstances, true)
        XCTAssertNil(MeetingRecordingSourceSnapshot.suggestedApplication(defaults: defaults, target: target, foreground: self.zoom, applications: [self.zoom]), "An explicit app-wide choice must also stay unavailable when the app is missing")
    }

    func testConfirmationCannotChangeAppProcessOrMicrophone() throws {
        var snapshot = self.snapshot()
        snapshot.selectedApplication?.windowID = 7
        let configuration = try snapshot.configuration(applications: [self.zoom, self.browser], microphones: [self.mic])
        XCTAssertEqual(configuration.application?.processID, 42)
        XCTAssertEqual(configuration.application?.windowID, 7)
        XCTAssertEqual(configuration.mode, .onlineCall)
        XCTAssertThrowsError(try snapshot.configuration(applications: [self.browser], microphones: [self.mic]))
        var restarted = self.zoom
        restarted.processID = 100
        XCTAssertThrowsError(try snapshot.configuration(applications: [restarted], microphones: [self.mic]))
        XCTAssertThrowsError(try snapshot.configuration(applications: [self.zoom], microphones: []))
        snapshot.selectedApplication = nil
        XCTAssertThrowsError(try snapshot.configuration(applications: [self.zoom], microphones: [self.mic]))
        snapshot.defaults.mode = .inRoom
        XCTAssertNil(try snapshot.configuration(applications: [], microphones: [self.mic]).application)
    }

    func testUnconfiguredAndExplicitSystemAudioDoNotRequireAnApplication() throws {
        let defaults = MeetingRecordingDefaults.unconfigured
        XCTAssertEqual(defaults.mode, .systemAudio)
        XCTAssertEqual(defaults.effectiveApplicationAudioScope, .systemAudio)
        XCTAssertEqual(MeetingRecordingSource(defaults: defaults), .systemAudio)
        let setup = MeetingTranscriptionSetupDraft(defaults: defaults, autoDetectEnabled: true, browserDetectionEnabled: true, fallbackLanguageCode: "en")
        XCTAssertEqual(setup.mode, .onlineCall, "The existing setup UI keeps computer-audio scope separate from meeting kind")
        XCTAssertEqual(setup.applicationAudioScope, .systemAudio)
        XCTAssertNil(try MeetingRecordingSourceResolver.resolve(
            mode: .onlineCall, source: .systemAudio, target: nil, applications: []
        ))
        var snapshot = self.snapshot()
        snapshot.defaults = defaults
        snapshot.selectedApplication = nil
        let currentDefault = try snapshot.configuration(applications: [], microphones: [self.mic])
        XCTAssertEqual(currentDefault.mode, .systemAudio)
        XCTAssertEqual(currentDefault.effectiveApplicationAudioScope, .systemAudio)
        XCTAssertNil(currentDefault.application)
        XCTAssertNoThrow(try currentDefault.validate())
        XCTAssertThrowsError(try snapshot.configuration(applications: [], microphones: []))
        snapshot.defaults.mode = .onlineCall
        snapshot.defaults.applicationAudioScope = .systemAudio
        snapshot.selectedApplication = nil
        let configuration = try snapshot.configuration(applications: [], microphones: [self.mic])
        XCTAssertEqual(configuration.mode, .onlineCall)
        XCTAssertEqual(configuration.effectiveApplicationAudioScope, .systemAudio)
        XCTAssertNil(configuration.application)
        try configuration.validate()
    }

    func testSourceResolverNeverSubstitutesAnApplicationOrAmbiguousProcess() throws {
        var duplicate = self.browser
        duplicate.processID = 99
        XCTAssertThrowsError(try MeetingRecordingSourceResolver.resolve(
            mode: .onlineCall,
            source: .application(bundleIdentifier: "browser", processID: nil, displayName: "Browser"),
            target: nil, applications: [self.browser, duplicate]
        ))
        XCTAssertEqual(try MeetingRecordingSourceResolver.resolve(
            mode: .onlineCall, source: MeetingRecordingSource(application: duplicate),
            target: nil, applications: [self.browser, duplicate]
        ), duplicate)
        XCTAssertThrowsError(try MeetingRecordingSourceResolver.resolve(
            mode: .onlineCall, source: MeetingRecordingSource(application: self.browser),
            target: nil, applications: [self.zoom]
        ))
        XCTAssertThrowsError(try MeetingRecordingSourceResolver.resolve(
            mode: .onlineCall, source: .automatic, target: nil, applications: [self.zoom]
        ))
    }

    func testFirstPressOnlyShowsSourcesAndSecondPressRecordsOnce() async {
        let defaultsBefore = SettingsStore.shared.meetingRecordingDefaults
        var calls = 0
        var receivedForeground: MeetingApplicationIdentity?
        let controller = MeetingRecordingSourcePromptController(
            showsPanel: false,
            load: { foreground in
                receivedForeground = foreground
                return self.snapshot()
            },
            start: { snapshot in
                calls += 1
                XCTAssertEqual(snapshot.selectedApplication, self.zoom)
            }
        )
        controller.handleShortcut(foreground: self.browser)
        await self.waitUntil { !controller.isLoading }
        XCTAssertEqual(receivedForeground, self.browser)
        XCTAssertTrue(controller.isPresented)
        XCTAssertEqual(calls, 0)
        controller.handleShortcut()
        controller.handleShortcut()
        await self.waitUntil { !controller.isPresented }
        XCTAssertEqual(calls, 1)
        XCTAssertFalse(controller.isStarting)
        XCTAssertEqual(SettingsStore.shared.meetingRecordingDefaults, defaultsBefore, "A temporary suggestion cannot overwrite saved sources")
    }

    func testCancelDuringDiscoveryIgnoresLateResultAndRapidPresses() async {
        var resume: CheckedContinuation<MeetingRecordingSourceSnapshot, Never>?
        var starts = 0
        let controller = MeetingRecordingSourcePromptController(
            showsPanel: false,
            load: { _ in
                await withCheckedContinuation { resume = $0 }
            },
            start: { _ in starts += 1 }
        )
        controller.handleShortcut(foreground: self.browser)
        await self.waitUntil { resume != nil }
        controller.handleShortcut()
        XCTAssertEqual(starts, 0)
        controller.cancel()
        resume?.resume(returning: self.snapshot())
        for _ in 0..<10 {
            await Task.yield()
        }
        XCTAssertFalse(controller.isPresented)
        XCTAssertFalse(controller.isLoading)
        XCTAssertNil(controller.snapshot)
        XCTAssertEqual(starts, 0)
    }

    func testFailureAllowsRetryAndFeatureDisableClearsPendingStart() async {
        var starts = 0
        let controller = MeetingRecordingSourcePromptController(showsPanel: false, load: { _ in self.snapshot() }, start: { _ in
            starts += 1
            throw MeetingCaptureError.applicationUnavailable("Zoom")
        })
        controller.handleShortcut()
        await self.waitUntil { !controller.isLoading }
        controller.confirm()
        await self.waitUntil { !controller.isStarting }
        XCTAssertTrue(controller.isPresented)
        XCTAssertNotNil(controller.errorMessage)
        controller.confirm()
        await self.waitUntil { !controller.isStarting }
        XCTAssertEqual(starts, 2)
        SettingsStore.shared.fluidMeetEnabled = false
        controller.confirm()
        XCTAssertFalse(controller.isPresented)
        XCTAssertFalse(controller.isStarting)
        XCTAssertEqual(starts, 2)
    }

    func testRefreshKeepsAnExplicitComputerAudioChoice() async {
        let controller = MeetingRecordingSourcePromptController(showsPanel: false, load: { _ in self.snapshot() }, start: { _ in XCTFail("Refreshing must not record") })
        controller.handleShortcut()
        await self.waitUntil { !controller.isLoading }
        controller.selectSystemAudio()
        controller.refresh()
        await self.waitUntil { !controller.isLoading }
        XCTAssertEqual(controller.snapshot?.defaults.mode, .onlineCall)
        XCTAssertEqual(controller.snapshot?.defaults.effectiveApplicationAudioScope, .systemAudio)
        XCTAssertNil(controller.snapshot?.selectedApplication)
        XCTAssertTrue(controller.canConfirm)
        controller.cancel()
    }

    func testCancelledStartCannotDismissANewerSourcePrompt() async {
        var resume: CheckedContinuation<Void, Never>?
        var starts = 0
        var firstStartWasCancelled = false
        let controller = MeetingRecordingSourcePromptController(showsPanel: false, load: { _ in self.snapshot() }, start: { _ in
            starts += 1
            if starts == 1 {
                await withCheckedContinuation { resume = $0 }
                firstStartWasCancelled = Task.isCancelled
            }
        })
        controller.handleShortcut()
        await self.waitUntil { !controller.isLoading }
        controller.confirm()
        await self.waitUntil { resume != nil }
        controller.cancel()
        XCTAssertFalse(controller.isPresented)
        XCTAssertFalse(controller.isStarting)
        controller.handleShortcut()
        await self.waitUntil { !controller.isLoading }
        resume?.resume()
        await self.waitUntil { firstStartWasCancelled }
        XCTAssertTrue(controller.isPresented, "A cancelled start must not dismiss a later source picker")
        XCTAssertTrue(controller.canConfirm)
        XCTAssertEqual(starts, 1)
        controller.confirm()
        await self.waitUntil { !controller.isPresented }
        XCTAssertEqual(starts, 2)
    }

    func testRefreshKeepsExplicitAppAndMicrophoneChoices() async {
        var initial = self.snapshot()
        let secondMic = MeetingMicrophoneIdentity(captureDeviceID: "second", coreAudioUID: "second", displayName: "Second microphone")
        initial.microphones = MeetingMicrophoneCatalogSnapshot(identities: [self.mic, secondMic], defaultCoreAudioUID: "mic")
        let controller = MeetingRecordingSourcePromptController(showsPanel: false, load: { _ in initial }, start: { _ in XCTFail("Refreshing must not record") })
        controller.handleShortcut()
        await self.waitUntil { !controller.isLoading }
        controller.selectApplication(self.browser)
        controller.selectMicrophone(secondMic.captureDeviceID)
        controller.refresh()
        await self.waitUntil { !controller.isLoading }
        XCTAssertEqual(controller.snapshot?.selectedApplication, self.browser)
        XCTAssertEqual(controller.snapshot?.selectedMicrophoneID, secondMic.captureDeviceID)
        XCTAssertEqual(controller.snapshot?.defaults.mode, .onlineCall)
        XCTAssertTrue(controller.canConfirm)
        controller.cancel()
    }

    func testRefreshRequiresAReplacementForADisconnectedMicrophone() async {
        let chosen = MeetingMicrophoneIdentity(captureDeviceID: "chosen", coreAudioUID: "chosen", displayName: "Chosen microphone")
        var loaded = self.snapshot()
        loaded.microphones = MeetingMicrophoneCatalogSnapshot(identities: [self.mic, chosen], defaultCoreAudioUID: "mic")
        var recordedMicrophone: String?
        let controller = MeetingRecordingSourcePromptController(showsPanel: false, load: { _ in loaded }, start: { snapshot in
            recordedMicrophone = try snapshot.configuration(applications: loaded.applications, microphones: loaded.microphones.identities).microphone.captureDeviceID
        })
        controller.handleShortcut()
        await self.waitUntil { !controller.isLoading }
        controller.selectMicrophone(chosen.captureDeviceID)

        loaded.microphones = MeetingMicrophoneCatalogSnapshot(identities: [self.mic], defaultCoreAudioUID: "mic")
        controller.refresh()
        await self.waitUntil { !controller.isLoading }
        XCTAssertNil(controller.snapshot?.selectedMicrophoneID)
        XCTAssertEqual(controller.snapshot?.microphoneSelectionLabel, AppLocalization.text("Choose a microphone…"))
        XCTAssertFalse(controller.canConfirm)
        controller.confirm()
        XCTAssertNil(recordedMicrophone)

        controller.refresh()
        await self.waitUntil { !controller.isLoading }
        XCTAssertNil(controller.snapshot?.selectedMicrophoneID, "Refreshing without a selection must not choose the default")
        XCTAssertFalse(controller.canConfirm)
        controller.selectMicrophone(self.mic.captureDeviceID)
        XCTAssertEqual(controller.snapshot?.microphoneSelectionLabel, self.mic.displayName)
        XCTAssertTrue(controller.canConfirm)
        controller.confirm()
        await self.waitUntil { !controller.isPresented }
        XCTAssertEqual(recordedMicrophone, self.mic.captureDeviceID)
    }

    func testFailedRefreshDoesNotForgetThePreviousMicrophone() async {
        let chosen = MeetingMicrophoneIdentity(captureDeviceID: "chosen", coreAudioUID: "chosen", displayName: "Chosen microphone")
        var loaded = self.snapshot()
        loaded.microphones = MeetingMicrophoneCatalogSnapshot(identities: [self.mic, chosen], defaultCoreAudioUID: "mic")
        var shouldFail = false
        var starts = 0
        let controller = MeetingRecordingSourcePromptController(
            showsPanel: false,
            load: { _ in
                if shouldFail { throw MeetingCaptureError.microphoneUnavailable }
                return loaded
            },
            start: { _ in starts += 1 }
        )
        controller.handleShortcut()
        await self.waitUntil { !controller.isLoading }
        controller.selectMicrophone(chosen.captureDeviceID)

        shouldFail = true
        controller.refresh()
        await self.waitUntil { !controller.isLoading }
        XCTAssertNotNil(controller.errorMessage)
        XCTAssertFalse(controller.canConfirm)
        controller.confirm()
        XCTAssertEqual(starts, 0)

        shouldFail = false
        loaded.microphones = MeetingMicrophoneCatalogSnapshot(identities: [self.mic], defaultCoreAudioUID: "mic")
        controller.refresh()
        await self.waitUntil { !controller.isLoading }
        XCTAssertNil(controller.snapshot?.selectedMicrophoneID)
        XCTAssertFalse(controller.canConfirm)
        controller.cancel()
    }

    func testFailedInitialDiscoveryKeepsThePageMicrophoneChoiceOnRetry() async {
        var shouldFail = true
        let controller = MeetingRecordingSourcePromptController(
            showsPanel: false,
            load: { _ in
                if shouldFail { throw MeetingCaptureError.microphoneUnavailable }
                return self.snapshot()
            },
            start: { _ in XCTFail("An unavailable microphone must not start recording") }
        )
        controller.handleShortcut(microphoneID: "disconnected")
        await self.waitUntil { !controller.isLoading }
        XCTAssertNotNil(controller.errorMessage)
        shouldFail = false
        controller.refresh()
        await self.waitUntil { !controller.isLoading }
        XCTAssertNil(controller.snapshot?.selectedMicrophoneID)
        XCTAssertFalse(controller.canConfirm)
        controller.cancel()
    }

    func testOnlyExplicitMicrophoneEditsBridgeSettingsAndPageUntilSuccessfulStart() async throws {
        let prompt = MeetingRecordingSourcePromptController(showsPanel: false)
        let chosen = MeetingMicrophoneIdentity(captureDeviceID: "virtual", coreAudioUID: "virtual", displayName: "Input")
        var editor = MeetingTranscriptionSetupDraft()
        editor.selectedMicrophoneID = self.mic.captureDeviceID
        editor.commitMicrophoneChoice(to: prompt)
        XCTAssertNil(prompt.pageMicrophone, "Saving unrelated settings must not pin a preselection")
        editor.chooseMicrophone(chosen)
        XCTAssertNil(prompt.pageMicrophone, "An unsaved edit belongs to Settings")
        editor.commitMicrophoneChoice(to: prompt)
        let choice = try XCTUnwrap(prompt.pageMicrophone)
        var page = MeetingTranscriptionSetupDraft()
        let devices = [self.mic, chosen]
        XCTAssertTrue(page.applyExplicitMicrophone(choice.microphone, from: devices))
        XCTAssertEqual(page.selectedMicrophoneID, chosen.captureDeviceID)
        for failure: Error in [CancellationError(), MeetingCaptureError.microphoneUnavailable] {
            do {
                try await prompt.startFromPage(choice, microphone: chosen, available: { devices }) { throw failure }
                XCTFail("A failed start cannot consume the choice")
            } catch {
                XCTAssertEqual(prompt.pageMicrophone, choice)
            }
        }
        var starts = 0
        try await prompt.startFromPage(choice, microphone: chosen, available: { devices }) { starts += 1 }
        XCTAssertEqual(starts, 1)
        XCTAssertNil(prompt.pageMicrophone)
        editor.commitMicrophoneChoice(to: prompt)
        XCTAssertNil(prompt.pageMicrophone, "An old editor must not repeat a consumed edit")
        var next = MeetingTranscriptionSetupDraft()
        XCTAssertFalse(next.applyExplicitMicrophone(prompt.pageMicrophone?.microphone, from: devices))
        try await prompt.startFromPage(nil, microphone: self.mic, available: {
            XCTFail("No extra device query for the automatic case")
            return []
        }) { starts += 1 }
        XCTAssertEqual(starts, 2)
    }

    func testExplicitInputCannotBecomeAnUnrelatedDeviceOrEscapeItsProfile() async throws {
        let prompt = MeetingRecordingSourcePromptController(showsPanel: false)
        var page = MeetingTranscriptionSetupDraft()
        var other = self.mic
        other.coreAudioUID = "replacement"
        prompt.rememberPageMicrophone(self.mic)
        let choice = try XCTUnwrap(prompt.pageMicrophone)
        for catalog in [[], [other]] {
            XCTAssertTrue(page.applyExplicitMicrophone(choice.microphone, from: catalog))
            XCTAssertNil(page.selectedMicrophoneID)
            do {
                try await prompt.startFromPage(choice, microphone: self.mic, available: { catalog }) {
                    XCTFail("A stale catalog cannot authorize a replacement")
                }
                XCTFail("A missing device must fail before capture")
            } catch MeetingCaptureError.microphoneUnavailable {}
            XCTAssertEqual(prompt.pageMicrophone, choice)
        }
        XCTAssertTrue(page.applyExplicitMicrophone(choice.microphone, from: [self.mic]))
        XCTAssertEqual(page.selectedMicrophoneID, self.mic.captureDeviceID)
        try await prompt.startFromPage(choice, microphone: self.mic, available: { [self.mic] }) {
            prompt.rememberPageMicrophone(self.mic)
        }
        XCTAssertNotNil(prompt.pageMicrophone)
        XCTAssertNotEqual(prompt.pageMicrophone, choice, "A newer explicit save is for the next recording")
        do {
            try await prompt.startFromPage(prompt.pageMicrophone, microphone: self.mic, available: {
                NotificationCenter.default.post(name: .settingsBackupDidRestore, object: nil)
                return [self.mic]
            }) { XCTFail("A restore invalidates the in-flight choice") }
            XCTFail("A restore supersedes the old start")
        } catch is CancellationError {}
        XCTAssertNil(prompt.pageMicrophone)
        prompt.rememberPageMicrophone(self.mic)
        let stale = try XCTUnwrap(prompt.pageMicrophone)
        try await prompt.prepareForPrivateProfileTransition()
        XCTAssertNil(prompt.pageMicrophone)
        prompt.handleShortcut(microphoneID: self.mic.captureDeviceID, pageMicrophone: stale)
        XCTAssertFalse(prompt.isPresented, "A delayed page callback cannot start discovery under the new profile")
    }

    func testExplicitSettingsMicrophoneReachesPagePickerAndOnlyItsConfirmedRecording() async throws {
        let chosen = MeetingMicrophoneIdentity(captureDeviceID: "virtual", coreAudioUID: "uid", displayName: "Input")
        var loaded = self.snapshot()
        loaded.microphones.identities.append(chosen)
        var confirmed: [String] = []
        let prompt = MeetingRecordingSourcePromptController(showsPanel: false, load: { _ in loaded }, start: { snapshot in
            let request = try snapshot.configuration(applications: loaded.applications, microphones: loaded.microphones.identities)
            let session = MeetingSession(configuration: request,
                timebase: .init(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil))
            confirmed.append(session.selectedMicrophone.captureDeviceID)
        })
        var editor = MeetingTranscriptionSetupDraft()
        editor.chooseMicrophone(chosen)
        editor.commitMicrophoneChoice(to: prompt)
        let choice = try XCTUnwrap(prompt.pageMicrophone)
        prompt.handleShortcut()
        await self.waitUntil { prompt.canConfirm }
        XCTAssertEqual(prompt.snapshot?.selectedMicrophoneID, self.mic.captureDeviceID, "The menu does not use the page selection")
        prompt.cancel()
        prompt.handleShortcut(microphoneID: chosen.captureDeviceID, pageMicrophone: choice)
        await self.waitUntil { prompt.canConfirm }
        prompt.confirm()
        prompt.cancel()
        XCTAssertEqual(prompt.pageMicrophone, choice)
        prompt.handleShortcut(microphoneID: chosen.captureDeviceID, pageMicrophone: choice)
        await self.waitUntil { prompt.canConfirm }
        XCTAssertTrue(confirmed.isEmpty, "A cancelled confirmation cannot consume the next presentation")
        loaded.microphones.identities[1].coreAudioUID = "replacement"
        prompt.confirm()
        await self.waitUntil { !prompt.isStarting }
        XCTAssertTrue(confirmed.isEmpty)
        XCTAssertNotNil(prompt.errorMessage)
        XCTAssertEqual(prompt.pageMicrophone, choice)
        loaded.microphones.identities[1] = chosen
        prompt.refresh()
        await self.waitUntil { prompt.canConfirm }
        XCTAssertEqual(prompt.snapshot?.selectedMicrophoneID, chosen.captureDeviceID)
        prompt.confirm()
        await self.waitUntil { !prompt.isPresented }
        XCTAssertEqual(confirmed, [chosen.captureDeviceID])
        XCTAssertNil(prompt.pageMicrophone)
    }

    func testPageMicrophoneChoiceSurvivesPickerDiscoveryAndConfirmation() async {
        let defaultsBefore = SettingsStore.shared.meetingRecordingDefaults
        let chosen = MeetingMicrophoneIdentity(captureDeviceID: "chosen", coreAudioUID: "chosen", displayName: "Chosen microphone")
        var loaded = self.snapshot()
        loaded.microphones = MeetingMicrophoneCatalogSnapshot(identities: [self.mic, chosen], defaultCoreAudioUID: "mic")
        var recordedMicrophone: String?
        let controller = MeetingRecordingSourcePromptController(showsPanel: false, load: { _ in loaded }, start: { snapshot in
            let configuration = try snapshot.configuration(applications: loaded.applications, microphones: loaded.microphones.identities)
            recordedMicrophone = configuration.microphone.captureDeviceID
        })
        controller.handleShortcut(microphoneID: chosen.captureDeviceID)
        await self.waitUntil { !controller.isLoading }
        XCTAssertEqual(controller.snapshot?.selectedMicrophoneID, chosen.captureDeviceID)
        XCTAssertNil(recordedMicrophone, "Opening the picker must not start capture")
        controller.refresh()
        await self.waitUntil { !controller.isLoading }
        XCTAssertEqual(controller.snapshot?.selectedMicrophoneID, chosen.captureDeviceID)
        controller.confirm()
        await self.waitUntil { !controller.isPresented }
        XCTAssertEqual(recordedMicrophone, chosen.captureDeviceID)
        XCTAssertEqual(SettingsStore.shared.meetingRecordingDefaults, defaultsBefore)
    }

    func testMissingPageMicrophoneRequiresAChoiceInsteadOfUsingDefaultInput() async {
        var starts = 0
        let controller = MeetingRecordingSourcePromptController(showsPanel: false, load: { _ in self.snapshot() }, start: { _ in starts += 1 })
        controller.handleShortcut(microphoneID: "disconnected")
        await self.waitUntil { !controller.isLoading }
        XCTAssertNil(controller.snapshot?.selectedMicrophoneID)
        XCTAssertFalse(controller.canConfirm)
        controller.confirm()
        XCTAssertEqual(starts, 0)
        controller.selectMicrophone(self.mic.captureDeviceID)
        XCTAssertTrue(controller.canConfirm)
        controller.confirm()
        await self.waitUntil { !controller.isPresented }
        XCTAssertEqual(starts, 1)
    }

    func testRecentTagMovesWithExplicitChoicesAndSurvivesReopening() async {
        let defaultsBefore = SettingsStore.shared.meetingRecordingDefaults
        var starts = 0
        let controller = MeetingRecordingSourcePromptController(showsPanel: false, load: { _ in self.snapshot() }, start: { _ in starts += 1 })
        controller.handleShortcut()
        await self.waitUntil { !controller.isLoading }
        XCTAssertNil(controller.snapshot?.availableRecentApplication, "An automatic suggestion is not a recent explicit choice")
        controller.selectApplication(self.browser)
        XCTAssertEqual(controller.snapshot?.applicationLabel(self.browser), AppLocalization.format("%@ (Last picked)", "Browser"))
        XCTAssertEqual(controller.snapshot?.applicationLabel(self.zoom), "Zoom")
        XCTAssertEqual(SettingsStore.shared.meetingRecentApplication, self.browser)
        controller.selectApplication(self.zoom)
        XCTAssertEqual(controller.snapshot?.applicationLabel(self.zoom), AppLocalization.format("%@ (Last picked)", "Zoom"))
        XCTAssertEqual(controller.snapshot?.applicationLabel(self.browser), "Browser")
        controller.selectApplication(nil)
        XCTAssertEqual(SettingsStore.shared.meetingRecentApplication, self.zoom, "In person keeps the last explicit app choice")
        XCTAssertEqual(controller.snapshot?.defaults.mode, .inRoom)
        XCTAssertNil(controller.snapshot?.selectedApplication)
        controller.selectSystemAudio()
        XCTAssertNil(SettingsStore.shared.meetingRecentApplication, "Explicit system audio clears the previous app choice")
        controller.selectApplication(self.browser)
        controller.cancel()

        let reopened = MeetingRecordingSourcePromptController(showsPanel: false, load: { _ in self.snapshot() }, start: { _ in starts += 1 })
        reopened.handleShortcut()
        await self.waitUntil { !reopened.isLoading }
        XCTAssertEqual(reopened.snapshot?.availableRecentApplication, self.browser)
        XCTAssertEqual(reopened.snapshot?.selectedApplication, self.browser, "The last explicit pick wins over the detected or foreground suggestion")
        XCTAssertEqual(reopened.snapshot?.applicationLabel(self.browser), AppLocalization.format("%@ (Last picked)", "Browser"))
        XCTAssertEqual(SettingsStore.shared.meetingRecordingDefaults.applicationBundleIdentifier, self.browser.bundleIdentifier)
        XCTAssertEqual(SettingsStore.shared.meetingRecordingDefaults.languageCode, defaultsBefore.languageCode)
        XCTAssertEqual(SettingsStore.shared.meetingRecordingDefaults.microphoneCaptureDeviceID, defaultsBefore.microphoneCaptureDeviceID)
        XCTAssertEqual(starts, 0)
        reopened.cancel()
    }

    func testMissingLastPickCannotBecomeTheDetectedAppOnOpenOrRefresh() async {
        SettingsStore.shared.meetingRecentApplication = self.browser
        var loaded = self.snapshot()
        loaded.applications = [self.zoom]
        var starts = 0
        let controller = MeetingRecordingSourcePromptController(showsPanel: false, load: { _ in loaded }, start: { _ in starts += 1 })
        controller.handleShortcut(foreground: self.zoom)
        await self.waitUntil { !controller.isLoading }
        XCTAssertNil(controller.snapshot?.selectedApplication)
        XCTAssertFalse(controller.canConfirm)
        XCTAssertTrue(controller.errorMessage?.contains("Browser") == true)
        controller.refresh()
        await self.waitUntil { !controller.isLoading }
        controller.confirm()
        XCTAssertNil(controller.snapshot?.selectedApplication)
        XCTAssertEqual(starts, 0)
        XCTAssertEqual(SettingsStore.shared.meetingRecentApplication, self.browser)
        controller.cancel()
    }

    /// Recovery after the captured process vanished: no running copy means the meeting app is gone, but
    /// several copies only mean recovery cannot pick one, and the call may still be live in one of them.
    func testRecoveryTellsAGoneAppFromSeveralRunningCopies() throws {
        let source = MeetingRecordingSource.application(bundleIdentifier: "zoom", processID: nil, displayName: "Zoom")
        XCTAssertThrowsError(try MeetingRecordingSourceResolver.resolveRecovery(source: source, applications: [self.browser])) {
            guard case MeetingCaptureError.applicationUnavailable("Zoom") = $0 else { return XCTFail("Expected unavailable, got \($0)") }
        }
        var second = self.zoom
        second.processID = 99
        XCTAssertThrowsError(try MeetingRecordingSourceResolver.resolveRecovery(source: source, applications: [self.zoom, second])) {
            guard case MeetingCaptureError.applicationAmbiguous("Zoom") = $0 else { return XCTFail("Expected ambiguous, got \($0)") }
        }
        let single = try MeetingRecordingSourceResolver.resolveRecovery(source: source, applications: [self.browser, second])
        XCTAssertEqual(single?.processID, 99)
    }

    func testRecentChoiceCoversRelaunchedAndDuplicateInstances() throws {
        var snapshot = self.snapshot()
        snapshot.recentApplication = self.browser
        var restarted = self.browser
        restarted.processID = 99
        snapshot.applications = [self.zoom, restarted]
        XCTAssertNil(snapshot.availableRecentApplication, "A missing exact PID must never select a replacement process")
        XCTAssertEqual(snapshot.applicationLabel(restarted), "Browser")
        var allInstances = self.browser
        allInstances.processID = nil
        allInstances.capturesAllInstances = true
        snapshot.recentApplication = allInstances
        XCTAssertEqual(snapshot.availableRecentApplication, allInstances)
        XCTAssertEqual(snapshot.applicationLabel(allInstances), AppLocalization.format("%@ (Last picked)", "Browser"))
        var duplicate = restarted
        duplicate.processID = 100
        snapshot.applications.append(duplicate)
        XCTAssertEqual(snapshot.availableRecentApplication?.capturesAllInstances, true)
        XCTAssertEqual(snapshot.applicationLabel(restarted), "Browser")
        snapshot.recentApplication = self.browser
        XCTAssertNil(snapshot.availableRecentApplication, "Duplicate replacements cannot widen a missing exact process choice")
        snapshot.recentApplication = duplicate
        XCTAssertEqual(snapshot.availableRecentApplication, duplicate)
        XCTAssertEqual(snapshot.applicationLabel(restarted), "Browser")
        XCTAssertEqual(snapshot.applicationLabel(duplicate), AppLocalization.format("%@ (Last picked)", "Browser"))
        snapshot.applications = [self.zoom]
        XCTAssertNil(snapshot.availableRecentApplication)
        XCTAssertEqual(snapshot.selectedApplication, self.zoom)
    }

    func testRecentApplicationFormatsPreserveTheAppNameInBothCatalogLanguages() {
        XCTAssertEqual(AppLocalization.format("%@ (Last picked)", language: .russian, bundle: .main, arguments: ["Browser"]), "Browser (последний выбор)")
        XCTAssertEqual(AppLocalization.format("%@ (Last picked)", language: .english, bundle: .main, arguments: ["Browser"]), "Browser (Last picked)")
    }

    func testRecentAppPersistenceDoesNotKeepWindowOrDisplayTargets() {
        var choice = self.browser
        choice.windowID = 7
        choice.displayID = 8
        SettingsStore.shared.meetingRecentApplication = choice
        let restored = SettingsStore.shared.meetingRecentApplication
        XCTAssertEqual(restored?.bundleIdentifier, choice.bundleIdentifier)
        XCTAssertEqual(restored?.processID, choice.processID)
        XCTAssertNil(restored?.windowID)
        XCTAssertNil(restored?.displayID)
    }

    func testOnlySourcePickerPanelsCanTakeKeyboardFocus() {
        let captions = MeetingFloatingCaptionsPanel()
        XCTAssertFalse(captions.canBecomeKey)
        captions.allowsKeyboardFocus = true
        XCTAssertTrue(captions.canBecomeKey)
    }

    func testPromptRendersAllChoicesWithoutRecordingOrChangingPreferences() async {
        let defaultsBefore = SettingsStore.shared.meetingRecordingDefaults
        var starts = 0
        var empty = self.snapshot()
        empty.selectedApplication = nil
        var inRoom = self.snapshot()
        inRoom.defaults.mode = .inRoom
        inRoom.selectedApplication = nil
        var unavailable = self.snapshot()
        unavailable.sourceMessage = "The selected app is no longer available. Refresh sources to choose it again."
        var recent = self.snapshot()
        recent.recentApplication = self.zoom
        var video = self.snapshot()
        video.windowVideo = MeetingVideoWindow(
            id: 8,
            processID: 42,
            bundleID: "zoom",
            application: "Synthetic",
            title: "A window with a deliberately long name",
            generation: video.profile.generation
        )
        for snapshot in [self.snapshot(), video, empty, inRoom, unavailable, recent] {
            SettingsStore.shared.meetingRecentApplication = snapshot.recentApplication
            let controller = MeetingRecordingSourcePromptController(showsPanel: false, load: { _ in snapshot }, start: { _ in starts += 1 })
            controller.handleShortcut()
            await self.waitUntil { !controller.isLoading }
            for scheme in [ColorScheme.dark, .light] {
                let content = MeetingRecordingSourcePromptContent(controller: controller)
                    .appTheme(.adaptive(accent: FluidBrandColors.blue, colorScheme: scheme))
                    .environment(\.colorScheme, scheme)
                let host = NSHostingView(rootView: content)
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 392, height: 348), styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
                window.contentView = host
                host.layoutSubtreeIfNeeded()
                host.displayIfNeeded()
                window.close()
            }
            controller.cancel()
        }
        XCTAssertEqual(starts, 0)
        XCTAssertEqual(SettingsStore.shared.meetingRecordingDefaults, defaultsBefore)
    }

    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<200 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Timed out waiting for the source prompt", file: file, line: line)
    }
}

extension MeetingRecordingSourceTests {
    func testSystemAudioModeKeepsTwoTrackContractAndNoApplicationFilter() throws {
        let microphone = MeetingMicrophoneIdentity(captureDeviceID: "synthetic-mic", displayName: "Fixture")
        let configuration = MeetingCaptureConfiguration(mode: .systemAudio, title: "Synthetic system audio",
            microphone: microphone, speakerProcessingMode: .streaming)
        XCTAssertTrue(configuration.mode.capturesComputerAudio)
        if case .systemAudio? = configuration.applicationAudioSource {} else { XCTFail("System audio must not select an application filter") }
        XCTAssertNoThrow(try configuration.validate())
        let session = MeetingSession(configuration: configuration,
            timebase: .init(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil))
        XCTAssertEqual(session.effectiveSpeakerProcessingMode, .streaming)
        let registered = MeetingTranscriptionBackendRegistry.makeDefault()
        let descriptor = try XCTUnwrap(registered.descriptor(for: .parakeetV2))
        let request = PichiMeetingProviderFactory.configuration(asrModel: "parakeet-tdt-v2", languageCode: "en",
            artifactFingerprintOverride: "synthetic-export", speakerProcessingMode: .streaming)
        XCTAssertNoThrow(try descriptor.validatePCMInput(configuration: request, mode: .systemAudio))
    }

    func testLegacySavedBundleDoesNotAuthorizeMultipleProcesses() throws {
        let first = MeetingApplicationIdentity(bundleIdentifier: "synthetic.browser", processID: 11, displayName: "Browser")
        let second = MeetingApplicationIdentity(bundleIdentifier: "synthetic.browser", processID: 12, displayName: "Browser")
        var defaults = MeetingRecordingDefaults.unconfigured
        defaults.mode = .onlineCall
        defaults.isConfigured = true
        defaults.applicationAudioScope = .selectedApplication
        defaults.applicationBundleIdentifier = first.bundleIdentifier
        XCTAssertThrowsError(try MeetingRecordingSourceResolver.resolve(mode: .onlineCall,
            source: MeetingRecordingSource(defaults: defaults), target: nil, applications: [first, second]))
        let legacy = try MeetingRecordingSourceResolver.resolve(mode: .onlineCall,
            source: MeetingRecordingSource(defaults: defaults), target: nil, applications: [first])
        XCTAssertEqual(legacy, first)
        defaults.applicationCapturesAllInstances = true
        let selected = try MeetingRecordingSourceResolver.resolve(mode: .onlineCall,
            source: MeetingRecordingSource(defaults: defaults), target: nil, applications: [first, second])
        XCTAssertEqual(selected?.capturesAllInstances, true)
        let decoded = try JSONDecoder().decode(MeetingRecordingDefaults.self, from: JSONEncoder().encode(defaults))
        XCTAssertEqual(decoded.applicationCapturesAllInstances, true)
    }

    func testExplicitAllInstancesAndLegacyProcessSelectionStayDistinct() throws {
        let first = MeetingApplicationIdentity(bundleIdentifier: "test.browser", processID: 11, displayName: "Browser")
        let second = MeetingApplicationIdentity(bundleIdentifier: "test.browser", processID: 12, displayName: "Browser")
        let exact = try MeetingRecordingSourceResolver.resolve(
            mode: .onlineCall, source: MeetingRecordingSource(application: first),
            target: nil, applications: [first, second]
        )
        XCTAssertEqual(exact?.processID, 11)
        XCTAssertNil(exact?.capturesAllInstances)
        let all = try MeetingRecordingSourceResolver.resolve(
            mode: .onlineCall, source: .allInstances(bundleIdentifier: "test.browser", displayName: "Browser"),
            target: nil, applications: [first, second]
        )
        XCTAssertEqual(all?.capturesAllInstances, true)
        XCTAssertNil(all?.processID)
        XCTAssertThrowsError(try MeetingRecordingSourceResolver.resolve(
            mode: .onlineCall, source: .allInstances(bundleIdentifier: "missing", displayName: "Missing"),
            target: nil, applications: [first, second]
        ))
    }

    func testLastAppDoesNotChangeMicrophoneOnlyOrSystemAudioDefaults() {
        let application = MeetingApplicationIdentity(bundleIdentifier: "test.browser", processID: 11, displayName: "Browser")
        var defaults = MeetingRecordingDefaults.unconfigured
        defaults.mode = .inRoom
        XCTAssertEqual(defaults.preferringLastPickedApplication(application), defaults)
        defaults.mode = .onlineCall
        defaults.applicationAudioScope = .systemAudio
        XCTAssertEqual(defaults.preferringLastPickedApplication(application), defaults)
    }
}
