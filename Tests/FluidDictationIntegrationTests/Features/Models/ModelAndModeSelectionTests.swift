@testable import FluidVoice_Debug
import CoreML
import PichiGigaAM
import XCTest

/// The measured choice of models, compute units and preview cadence in one place. A change here
/// needs new speed, energy and quality measurements, so a merge must not make it by accident.
final class ModelAndModeSelectionTests: XCTestCase {
    func testRussianDictationUsesTheNeuralEngineExportOnMac() throws {
        try XCTSkipUnless(CPUArchitecture.isAppleSilicon)
        XCTAssertEqual(SettingsStore.SpeechModel.defaultModel, .gigaam)
        let mac = GigaAMResourcePolicy(hasGPU: true, physicalMemory: 16 * 1_073_741_824)
        XCTAssertEqual(mac.preferredDownload, GigaAMModelCatalog.coreMLModel,
                       "The GGUF export on the GPU used 73 J where Core ML used 25 J for the same 45 seconds")
        XCTAssertNil(mac.defaultCPUReason)
    }

    func testDictationPreviewsKeepTheirMeasuredCadence() {
        let cadence: [(model: SettingsStore.SpeechModel, interval: Double, minimum: Double)] = [
            (.gigaam, 0.5, 0.5),
            (.parakeetTDT, 0.6, 1.0),
            (.parakeetTDTv2, 0.6, 1.0),
            (.fluidParakeetPro, 0.6, 1.0),
            (.fluidParakeetMini, 0.6, 1.0),
            (.parakeetRealtime, 0.2, 0.2),
            (.nemotronStreaming, 0.32, 0.64),
            (.cohereTranscribeSixBit, 1.0, 1.5),
        ]
        for entry in cadence {
            XCTAssertEqual(entry.model.streamingPreviewIntervalSeconds, entry.interval, entry.model.rawValue)
            XCTAssertEqual(entry.model.minimumStreamingPreviewSeconds, entry.minimum, entry.model.rawValue)
        }
    }

    @MainActor
    func testEveryMeetingModelKeepsItsSpeakerProfiles() throws {
        let models = PichiMeetingProviderFactory.retranscriptionModels
        XCTAssertEqual(Set(models), [.gigaam, .whisperTiny, .parakeetTDT, .parakeetTDTv2, .fluidParakeetPro])
        for model in models {
            let live = try XCTUnwrap(PichiMeetingProviderFactory.speakerModelStore(for: model.rawValue, speakerProcessingMode: .streaming))
            XCTAssertTrue(live === MeetingDiarizationModelStore.shared(for: .experimentalFast128FP16CPU), model.rawValue)
            let saved = try XCTUnwrap(PichiMeetingProviderFactory.speakerModelStore(for: model.rawValue, speakerProcessingMode: .afterRecording))
            XCTAssertTrue(saved === MeetingDiarizationModelStore.shared(for: .fast32SplitW8A8), model.rawValue)
        }
        XCTAssertEqual(MeetingNemotronModelProfile.experimentalFast128FP16CPU.computePreference, .cpuOnly)
        XCTAssertEqual(MeetingNemotronModelProfile.fast32SplitW8A8.computePreference, .devicePreferred)
        #if arch(arm64)
        XCTAssertEqual(MeetingFast32ComputePolicy.units(hasNeuralEngine: true), .cpuAndNeuralEngine)
        XCTAssertEqual(MeetingFast32ComputePolicy.units(hasNeuralEngine: false), .cpuAndGPU)
        #endif
    }
}
