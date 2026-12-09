@preconcurrency import CoreML
import Foundation
@testable import PichiVoiceMobile
import XCTest
#if arch(arm64)
import FluidAudio
#endif

/// The iOS app must ship the Fluid Speech Pro preprocessor that `LocalParakeetModelLoader`
/// substitutes for the original Pro v1 archive; without it every Pro v1 load on iOS throws.
/// Only the bundled resource is used: no model weights are downloaded and no audio is recorded.
final class MobileProPreprocessorResourceTests: XCTestCase {
    #if arch(arm64)
    func testAppBundleShipsProPreprocessorThatLoadsOnCPU() async throws {
        let url = try XCTUnwrap(LocalParakeetModelLoader.preprocessorURL(
            for: .fluidParakeetPro,
            archiveSHA256: ParakeetSpeechModelCatalog.proVersion1ArchiveSHA256
        ))
        XCTAssertEqual(url.pathExtension, "mlmodelc")
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuOnly
        let model = try await MLModel.load(contentsOf: url, configuration: configuration)
        let inputs = model.modelDescription.inputDescriptionsByName
        XCTAssertNotNil(inputs["audio_signal"])
        XCTAssertNotNil(inputs["audio_length"])
    }

    func testMissingPreprocessorMessageIsTranslatedAndNamesThisApp() {
        let key = "The Fluid Speech Pro audio processor is missing from this app. Reinstall FluidVoice to restore it."
        let bundle = Bundle(for: FluidAudioProvider.self)
        let russian = AppBrand.text(key, profile: AppBrand.profile, language: .russian, bundle: bundle)
        XCTAssertNotEqual(russian, key)
        XCTAssertTrue(russian.contains(AppBrand.profile.appName))
        XCTAssertTrue(russian.contains("Fluid Speech Pro"))
    }
    #endif
}
