@testable import FluidVoice_Debug
import XCTest
#if arch(arm64)
import FluidAudio
#endif

/// Pichi: a recording may end without a final pass, as a silent one does. Its preview stream must end with it, or the
/// next recording is taken for the continuation of the old one and loses its first words.
@MainActor
final class PreviewStreamEndTests: XCTestCase {
    /// Counts samples as the streaming providers do: only what lies beyond the stream already heard is new.
    @MainActor private final class StreamingProvider: TranscriptionProvider {
        let name = "Synthetic stream"
        let isAvailable = true
        let isReady = true
        private(set) var streamed = 0
        private(set) var events: [String] = []

        func prepare(progressHandler: ((ModelPreparationProgress) -> Void)?) async throws {}
        func modelsExistOnDisk() -> Bool { true }

        func transcribeStreaming(_ samples: [Float]) async throws -> ASRTranscriptionResult {
            self.streamed = max(self.streamed, samples.count)
            return ASRTranscriptionResult(text: "", confidence: 0)
        }

        func transcribe(_ samples: [Float]) async throws -> ASRTranscriptionResult {
            let fresh = samples.dropFirst(self.streamed).count
            self.streamed = 0
            return ASRTranscriptionResult(text: "heard \(fresh)", confidence: 1)
        }

        func cancelStreamingSession() async {
            self.events.append("stream closed")
            self.streamed = 0
        }

        func endAdmittedTranscription(leaseID: UUID) async {
            self.events.append("options released")
        }
    }

    func testARecordingWithoutAFinalPassLeavesNoStreamToTheNextOne() async throws {
        let asr = ASRService(meetingModelResidency: MeetingModelResidencyCoordinator())
        let provider = StreamingProvider()
        asr.modelProvidersForTesting[SettingsStore.shared.selectedSpeechModel] = provider

        let silent = try asr.acquireExclusiveActivity(.dictation)
        _ = try asr.beginAdmittedTranscription(lease: silent)
        _ = try await provider.transcribeStreaming([Float](repeating: 0, count: 16_000))
        await asr.endAdmittedTranscription(lease: silent)
        asr.releaseExclusiveActivity(silent)
        XCTAssertEqual(provider.events, ["stream closed", "options released"])

        let spoken = try asr.acquireExclusiveActivity(.dictation)
        let admitted = try asr.beginAdmittedTranscription(lease: spoken)
        let result = try await admitted.transcribeFinal([Float](repeating: 0.1, count: 20_000))
        XCTAssertEqual(result.text, "heard 20000", "The first second belongs to this recording")
        await asr.endAdmittedTranscription(lease: spoken)
        asr.releaseExclusiveActivity(spoken)
    }

    #if DEBUG && arch(arm64)
    func testNemotronForgetsTheStreamOfASilentRecording() async throws {
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent("PreviewStreamEnd-\(UUID().uuidString)")
        for mode: NemotronProvider.Mode in [.streaming, .streaming320] {
            let provider = NemotronProvider(mode: mode)
            provider.installManagerForTesting(NemotronStreamingAsrManager(), cacheDirectory: cache)
            // Without a model the preview fails after it has taken the samples over.
            _ = try? await provider.transcribeStreaming([Float](repeating: 0, count: 1600))
            XCTAssertEqual(provider.streamedSampleCountForTesting, 1600)

            await provider.cancelStreamingSession()

            XCTAssertEqual(provider.streamedSampleCountForTesting, 0)
            XCTAssertTrue(provider.isReady, "The model stays loaded for the next recording")
        }
    }
    #endif
}
