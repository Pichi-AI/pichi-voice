@testable import FluidVoice_Debug
import Foundation
#if arch(arm64)
import FluidAudio
#endif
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

    #if arch(arm64)
    /// Check the shared text pass on a real local model with no pronunciation adapter.
    func testWhisperTinyRuleOnHeldOutSpeechWhenEnabled() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let directory = env["PICHI_WHISPER_MODEL_DIR"], let root = env["PICHI_DICTIONARY_SPEECH_DIR"] else {
            throw XCTSkip("Set the isolated Whisper Tiny model and synthetic dictionary speech directories")
        }
        let settings = SettingsStore.shared
        let model = settings.selectedSpeechModel, entries = settings.customDictionaryEntries
        let history = settings.saveTranscriptionHistory
        defer {
            settings.selectedSpeechModel = model
            settings.customDictionaryEntries = entries
            settings.saveTranscriptionHistory = history
            ASRService.invalidateDictionaryCache()
        }
        settings.selectedSpeechModel = .whisperTiny
        settings.saveTranscriptionHistory = false
        for (language, trigger) in [("ru", "сегодня"), ("en", "yesterday")] {
            let provider = WhisperProvider(modelDirectory: URL(fileURLWithPath: directory), modelOverride: .whisperTiny, languageCodeOverride: language)
            guard provider.modelsExistOnDisk() else { return XCTFail("Use a verified local Whisper Tiny copy") }
            let service = ASRService(meetingModelResidency: MeetingModelResidencyCoordinator())
            service.modelProvidersForTesting[.whisperTiny] = provider
            do {
                var recognized = 0, applied = 0
                let label = "PersonalName"
                for index in 1...6 {
                    let path = URL(fileURLWithPath: root).appendingPathComponent(language + String(index) + ".wav").path
                    let samples = try AudioConverter().resampleAudioFile(path: path)
                    settings.customDictionaryEntries = []
                    ASRService.invalidateDictionaryCache()
                    let original = try await service.transcribeSamplesForAPI(samples).text
                    XCTAssertFalse(original.isEmpty)
                    XCTAssertFalse(original.contains(label))
                    let match = original.range(of: trigger, options: .caseInsensitive)
                    if match != nil { recognized += 1 }
                    settings.customDictionaryEntries = [.init(triggers: [trigger], replacement: label)]
                    ASRService.invalidateDictionaryCache()
                    let result = try await service.transcribeSamplesForAPI(samples).text
                    if result.contains(label) { applied += 1 }
                    if index > 3 { XCTAssertEqual(result, original) }
                    let expected = match.map { original.replacingCharacters(in: $0, with: label) } ?? original
                    XCTAssertEqual(result, expected)
                    if index == 1 {
                        settings.customDictionaryEntries = []
                        ASRService.invalidateDictionaryCache()
                        let restored = try await service.transcribeSamplesForAPI(samples).text
                        XCTAssertEqual(restored, original)
                    }
                }
                print("WHISPER_DICTIONARY language=\(language) recognized=\(recognized)/3 applied=\(applied)/3")
                XCTAssertGreaterThan(recognized, 0)
                XCTAssertEqual(applied, recognized)
                XCTAssertNil(provider.pronunciationProfileModelKey)
            } catch {
                await service.shutdownForTermination()
                await provider.releaseResidency()
                throw error
            }
            await service.shutdownForTermination()
            await provider.releaseResidency()
        }
    }

    #endif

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
