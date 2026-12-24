import AppKit
@testable import FluidVoice_Debug
import XCTest

/// A dictation in progress in a profile of its own, without a microphone or a model: the words come from the test.
/// The field it was started in belongs to the test's own process, so nothing can be typed into another app.
@MainActor
final class SyntheticDictation {
    @MainActor private final class Recognizer: TranscriptionProvider {
        let name = "Synthetic dictation"
        let isAvailable = true
        let isReady = true
        private let words: String

        init(words: String) { self.words = words }
        func prepare(progressHandler: ((ModelPreparationProgress) -> Void)?) async throws {}
        func modelsExistOnDisk() -> Bool { true }
        func transcribe(_: [Float]) async throws -> ASRTranscriptionResult {
            ASRTranscriptionResult(text: self.words, confidence: 1)
        }
    }

    let asr = ASRService(meetingModelResidency: MeetingModelResidencyCoordinator())
    let history: TranscriptionHistoryStore
    private let words: String
    private let folder: URL
    private var undo: [() -> Void] = []

    init(words: String) throws {
        self.words = words
        self.folder = FileManager.default.temporaryDirectory.appendingPathComponent("SyntheticDictation-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: self.folder, withIntermediateDirectories: true)
        let profile = (PrivateProfileStorage.current, PrivateProfileStorage.acceptsNewWork)
        PrivateProfileStorage.select(try PrivateProfileStorage.proposed(context: nil, generation: UUID(), legacyRootDirectory: self.folder))
        self.history = TranscriptionHistoryStore.shared
        let folder = self.folder
        self.undo.append {
            PrivateProfileStorage.select(profile.0)
            if !profile.1 { PrivateProfileStorage.closeAdmission() }
            try? FileManager.default.removeItem(at: folder)
        }
        // A finished dictation counts toward the survey question.
        let survey = PichiDefaultsSnapshot(
            PichiSurveyCoordinator.shared.schedule.defaults, keys: [PichiSurveySchedule.clockStartKey, PichiSurveySchedule.recordingCountKey]
        )
        self.undo.append { survey.restore() }
        self.set(\.saveTranscriptionHistory, to: true)
        self.set(\.saveAudioWithTranscriptionHistory, to: false)
        self.set(\.returnDictationToStartingField, to: true)
        self.set(\.copyTranscriptionToClipboard, to: false)
        self.set(\.enableTranscriptionSounds, to: false)
        self.set(\.overlayClosingAnimationEnabled, to: false)
        self.set(\.customDictionaryEntries, to: [])
        let notch = NotchContentState.shared
        let target = (notch.recordingTargetContext, notch.recordingTargetPID, notch.mode)
        self.undo.append { (notch.recordingTargetContext, notch.recordingTargetPID, notch.mode) = target }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        notch.recordingTargetPID = ownPID
        notch.recordingTargetContext = .init(
            id: UUID(), pid: ownPID, bundleIdentifier: Bundle.main.bundleIdentifier, window: nil, element: nil
        )
    }

    /// Puts the recognizer into the middle of a recording that `view` owns, as after the dictation key.
    func record(in view: ContentView) throws {
        self.asr.modelProvidersForTesting[SettingsStore.shared.selectedSpeechModel] = Recognizer(words: self.words)
        self.asr.isAsrReady = true
        let lease = try self.asr.acquireExclusiveActivity(.dictation)
        self.asr.configureDictationModeSwitchForTesting(ownedLease: lease)
        _ = try self.asr.beginAdmittedTranscription(lease: lease)
        let microphone = DirectCoreAudioLifecycleController(
            packetHandler: self.asr.recoveryPacketHandlerForTesting,
            inputFactory: { _, _ in throw CocoaError(.fileReadUnknown) },
            fingerprintReader: { _ in throw CocoaError(.fileReadUnknown) },
            installsHardwareListeners: false,
            deviceSnapshotReader: { _ in throw CocoaError(.fileReadUnknown) },
            deviceLivenessReader: { _ in nil },
            deviceResolver: { _ in throw CocoaError(.fileReadUnknown) },
            onFormatInvalidated: { _ in }
        )
        self.asr.configureAudioRouteRecoveryForTesting(
            controller: microphone, devices: [], initialSamples: [Float](repeating: 0.1, count: 16_000)
        )
        XCTAssertNil(view.beginDictationModeSwitchForTesting(), "The recording goes on as a dictation")
    }

    /// The History entry and the Stop callback that a started dictation reserves.
    func reserveOutput(in view: ContentView) throws {
        let output = try PrivateDictationCaptureOutput(
            id: UUID(), savesHistory: true, savesAudio: false, transcriptionModel: "Synthetic dictation"
        )
        XCTAssertTrue(PrivateProfileService.shared.installCaptureStopHandler(id: output.id) {})
        self.undo.append { PrivateProfileService.shared.clearCaptureStopHandler(id: output.id) }
        view.ownRecordingForTesting(output)
    }

    /// Joins the recognizer, then puts the profile, the settings and the overlay's state back.
    func end() async {
        let asr = self.asr
        if asr.isRunning { Task { await asr.stopWithoutTranscription() } }
        await self.wait(for: "the recognizer to be released") { !asr.isRunning && asr.activeExclusiveActivity == nil }
        self.undo.reversed().forEach { $0() }
        self.undo = []
    }

    func wait(for what: String, file: StaticString = #filePath, line: UInt = #line, until condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(10)
        while !condition() {
            guard Date() < deadline else { return XCTFail("Timed out waiting for \(what)", file: file, line: line) }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    private func set<Value>(_ path: ReferenceWritableKeyPath<SettingsStore, Value>, to value: Value) {
        let settings = SettingsStore.shared
        let old = settings[keyPath: path]
        settings[keyPath: path] = value
        self.undo.append { settings[keyPath: path] = old }
    }
}
