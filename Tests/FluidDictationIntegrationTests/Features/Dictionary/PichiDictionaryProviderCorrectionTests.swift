@testable import FluidVoice_Debug
import Foundation
import XCTest

#if DEBUG
@MainActor
final class PichiDictionaryProviderCorrectionTests: XCTestCase {
    private final class SyntheticProvider: TranscriptionProvider {
        let name = "Synthetic correction"
        let isAvailable = true
        let isReady = true
        var calls = 0
        func modelsExistOnDisk() -> Bool { true }
        func prepare(progressHandler: ((ModelPreparationProgress) -> Void)?) async throws {}
        func transcribe(_ samples: [Float]) async throws -> ASRTranscriptionResult {
            self.calls += 1
            return ASRTranscriptionResult(text: "Пиччи здесь.", confidence: 1)
        }
    }

    func testNextDictationForEachProvider() async throws {
        let settings = SettingsStore.shared
        let model = settings.selectedSpeechModel, previous = settings.customDictionaryEntries
        let history = settings.saveTranscriptionHistory, enabled = settings.automaticDictionaryLearningEnabled
        settings.saveTranscriptionHistory = false
        settings.automaticDictionaryLearningEnabled = true
        settings.customDictionaryEntries = []
        defer {
            settings.selectedSpeechModel = model
            settings.customDictionaryEntries = previous
            settings.saveTranscriptionHistory = history
            settings.automaticDictionaryLearningEnabled = enabled
            ASRService.invalidateDictionaryCache()
        }
        ASRService.invalidateDictionaryCache()
        XCTAssertEqual(ASRService.applyCustomDictionary("Пиччи здесь."), "Пиччи здесь.")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PronunciationDictionaryStore(fileURL: directory.appendingPathComponent("test.json"))
        let worker = DictionaryAudioLearningService(store: store)
        let receipt = try XCTUnwrap(worker.saveCorrectionWithoutAudio(candidate: .init(heardText: "пиччи", correctedText: "Pichi"),
            evidenceID: UUID(),
            learnSpelling: true,
            isValid: { true }))
        for route in [SettingsStore.SpeechModel.parakeetTDT, .gigaam, .whisperTiny] {
            settings.selectedSpeechModel = route
            let provider = SyntheticProvider()
            let service = ASRService(meetingModelResidency: MeetingModelResidencyCoordinator())
            service.modelProvidersForTesting[route] = provider
            service.isAsrReady = true
            let lease = try service.acquireExclusiveActivity(.dictation)
            service.configureDictationModeSwitchForTesting(ownedLease: lease)
            _ = try service.beginAdmittedTranscription(lease: lease)
            let capture = DirectCoreAudioLifecycleController(
                packetHandler: service.recoveryPacketHandlerForTesting,
                inputFactory: { _, _ in throw CocoaError(.fileReadUnknown) },
                fingerprintReader: { _ in throw CocoaError(.fileReadUnknown) },
                installsHardwareListeners: false,
                deviceSnapshotReader: { _ in throw CocoaError(.fileReadUnknown) },
                deviceLivenessReader: { _ in nil },
                deviceResolver: { _ in throw CocoaError(.fileReadUnknown) },
                onFormatInvalidated: { _ in })
            service.configureAudioRouteRecoveryForTesting(controller: capture, devices: [], initialSamples: [Float](repeating: 0.1, count: 16_000))
            let result = await service.stop(onCaptureStopped: {})
            XCTAssertEqual(provider.calls, 1, route.rawValue)
            XCTAssertEqual(result, "Pichi здесь.", route.rawValue)
            await service.shutdownForTermination()
        }
        _ = try await worker.undoSavedCorrection(receipt)
        XCTAssertEqual(ASRService.applyCustomDictionary("Пиччи здесь."), "Пиччи здесь.")
        await worker.prepareForPrivateProfileTransition()
    }
}
#endif
