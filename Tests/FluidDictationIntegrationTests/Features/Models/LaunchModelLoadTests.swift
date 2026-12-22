@testable import FluidVoice_Debug
import Foundation
import XCTest

#if DEBUG
/// The installed speech model starts loading right after the first frame, before audio devices are touched.
@MainActor
final class LaunchModelLoadTests: XCTestCase {
    private final class Provider: TranscriptionProvider {
        let name = "Synthetic launch model"
        let isAvailable = true
        private(set) var isReady = false
        private(set) var existenceChecks = 0
        private(set) var prepareCalls = 0
        private(set) var loadWasCancelled = false
        var isHeld = false

        func modelsExistOnDisk() -> Bool {
            self.existenceChecks += 1
            return true
        }

        func prepare(progressHandler: ((ModelPreparationProgress) -> Void)?) async throws {
            self.prepareCalls += 1
            while self.isHeld {
                if Task.isCancelled { self.loadWasCancelled = true; throw CancellationError() }
                try? await Task.sleep(nanoseconds: 2_000_000)
            }
            self.isReady = true
        }

        func transcribe(_ samples: [Float]) async throws -> ASRTranscriptionResult { .init(text: "", confidence: 0) }
        func releaseResidency() async { self.isReady = false }
    }

    private var previousModel: SettingsStore.SpeechModel?

    override func setUp() async throws {
        try await super.setUp()
        self.previousModel = SettingsStore.shared.selectedSpeechModel
        SettingsStore.shared.selectedSpeechModel = .gigaam
    }

    override func tearDown() async throws {
        if let previousModel { SettingsStore.shared.selectedSpeechModel = previousModel }
        try await super.tearDown()
    }

    private func makeService(_ provider: Provider, model: SettingsStore.SpeechModel = .gigaam) -> ASRService {
        let service = ASRService(meetingModelResidency: MeetingModelResidencyCoordinator())
        service.modelProvidersForTesting[model] = provider
        self.addTeardownBlock { @MainActor in
            provider.isHeld = false
            await service.shutdownForTermination()
        }
        return service
    }

    func testTheModelIsReadyBeforeAudioInitialization() async {
        let provider = Provider(), service = self.makeService(provider)
        service.startInstalledModelLoadBeforeAudio()
        service.startInstalledModelLoadBeforeAudio()
        let isReady = await self.waitUntil { service.isAsrReady }

        XCTAssertTrue(isReady)
        XCTAssertEqual(provider.prepareCalls, 1, "Repeated appearances of the window share one load")
        // `initialize()` reads the microphone permission first, after the audio gate.
        XCTAssertEqual(service.micStatus, .notDetermined, "No audio call may precede the model load")
    }

    func testAProfileChangeEndsTheLoadInsteadOfBeingRefused() async {
        let provider = Provider(), service = self.makeService(provider)
        provider.isHeld = true
        service.startInstalledModelLoadBeforeAudio()
        let isLoading = await self.waitUntil { provider.prepareCalls == 1 }
        XCTAssertTrue(isLoading)
        XCTAssertFalse(service.canBeginPrivateProfileTransition)

        await service.cancelLaunchModelLoadAndWait()
        XCTAssertTrue(provider.loadWasCancelled)
        XCTAssertTrue(service.canBeginPrivateProfileTransition)

        provider.isHeld = false
        service.startInstalledModelLoadBeforeAudio()
        let isReady = await self.waitUntil { service.isAsrReady }
        XCTAssertTrue(isReady, "The next window loads the model again")
    }

    func testAnActiveRecordingKeepsItsModelLoad() async throws {
        let provider = Provider(), service = self.makeService(provider)
        provider.isHeld = true
        service.startInstalledModelLoadBeforeAudio()
        let isLoading = await self.waitUntil { provider.prepareCalls == 1 }
        XCTAssertTrue(isLoading)
        let lease = try service.acquireExclusiveActivity(.dictation)
        defer { service.releaseExclusiveActivity(lease) }

        await service.cancelLaunchModelLoadAndWait()
        XCTAssertFalse(provider.loadWasCancelled)
        provider.isHeld = false
        let isReady = await self.waitUntil { service.isAsrReady }
        XCTAssertTrue(isReady)
    }

    func testAMeetingEndsTheLoadAndTheModelReturnsAfterIt() async throws {
        let provider = Provider(), service = self.makeService(provider)
        provider.isHeld = true
        service.startInstalledModelLoadBeforeAudio()
        let isLoading = await self.waitUntil { provider.prepareCalls == 1 }
        XCTAssertTrue(isLoading)
        let lease = try service.acquireExclusiveActivity(.meeting)
        defer { service.releaseExclusiveActivity(lease) }

        try await service.suspendDictationModelsForMeetingCapture(lease)
        XCTAssertTrue(provider.loadWasCancelled)
        XCTAssertFalse(service.isAsrReady)
        XCTAssertEqual(provider.prepareCalls, 1, "Nothing loads the dictation model during the meeting")

        provider.isHeld = false
        await service.finishDictationModelsAfterMeetingCapture(lease)
        await service.waitForDictationModelRestoreForTesting()
        XCTAssertEqual(provider.prepareCalls, 2)
        XCTAssertTrue(service.isAsrReady, "The load the meeting cut short is finished after it")
    }

    func testAMeetingStillWaitsForAModelThePersonPrepares() async throws {
        let provider = Provider(), service = self.makeService(provider)
        provider.isHeld = true
        let preparation = Task { try await service.ensureAsrReady() }
        let isLoading = await self.waitUntil { provider.prepareCalls == 1 }
        XCTAssertTrue(isLoading)
        let lease = try service.acquireExclusiveActivity(.meeting)
        defer { service.releaseExclusiveActivity(lease) }

        do {
            try await service.suspendDictationModelsForMeetingCapture(lease)
            XCTFail("A preparation somebody asked for keeps its place")
        } catch MeetingModelResidencyError.busy {}
        XCTAssertFalse(provider.loadWasCancelled)
        provider.isHeld = false
        try await preparation.value
        await service.finishDictationModelsAfterMeetingCapture(lease)
        XCTAssertTrue(service.isAsrReady)
    }

    func testSystemRecognizersWaitForTheAudioGate() async {
        SettingsStore.shared.selectedSpeechModel = .appleSpeech
        let provider = Provider(), service = self.makeService(provider, model: .appleSpeech)
        service.startInstalledModelLoadBeforeAudio()
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(provider.existenceChecks, 0)
        XCTAssertEqual(provider.prepareCalls, 0)
    }

    private func waitUntil(_ predicate: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(10)
        while !predicate(), Date() < deadline { try? await Task.sleep(nanoseconds: 5_000_000) }
        return predicate()
    }
}
#endif
