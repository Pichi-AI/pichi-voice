@testable import FluidVoice_Debug
import XCTest

/// Pichi: the parent recommends its own models to everyone. Pichi starts in Russian with GigaAM, so the same
/// shared rule must keep that engine for Russian and must not offer models that do not know the language.
@MainActor
final class PichiModelRecommendationTests: XCTestCase {
    private let all = SettingsStore.SpeechModel.allCases

    private func bytes(_ gigabytes: UInt64) -> UInt64 { gigabytes * 1024 * 1024 * 1024 }

    /// One suite serves every run, so runs add no preferences domain of their own.
    private func settings(_ model: SettingsStore.SpeechModel, whisperLanguage: String? = nil) throws -> SettingsStore {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "PichiModelRecommendationTests"))
        let settings = SettingsStore(defaults: defaults, initializeDesktop: false)
        settings.selectedSpeechModel = model
        settings.selectedWhisperLanguageCode = whisperLanguage
        return settings
    }

    func testRussianKeepsTheEngineTheAppStartsWithAtEveryMemorySize() {
        XCTAssertEqual(AppBrand.packagedPackage.style?.defaultOnboardingLanguageID, "ru")
        for gigabytes: UInt64 in [4, 8, 16, 128] {
            XCTAssertEqual(
                DashboardModelRecommendationPolicy.speechModel(memoryBytes: self.bytes(gigabytes), language: "ru", available: self.all),
                .gigaam, "\(gigabytes) GB")
            let picker = SpeechModelPickerContent(languageID: "ru", memoryBytes: self.bytes(gigabytes), availableModels: self.all)
            XCTAssertEqual(picker.recommended, .gigaam, "\(gigabytes) GB")
            XCTAssertEqual(picker.models.first, .gigaam, "The recommended model opens the list")
            XCTAssertEqual(picker.models.count, Set(picker.models).count)
        }
        XCTAssertNil(SpeechModelPickerContent(languageID: "ru", memoryBytes: nil, availableModels: self.all).recommended,
                     "Like every recommendation, it waits until the Mac is known")
    }

    func testOtherLanguagesAndMacsWithoutTheEngineFollowTheParentsRule() {
        func model(_ language: String, _ gigabytes: UInt64, _ available: [SettingsStore.SpeechModel]) -> SettingsStore.SpeechModel? {
            DashboardModelRecommendationPolicy.speechModel(memoryBytes: self.bytes(gigabytes), language: language, available: available)
        }
        XCTAssertEqual(model("en", 16, self.all), .fluidParakeetPro)
        XCTAssertEqual(model("uk", 8, self.all), .fluidParakeetMini)
        XCTAssertEqual(model("ja", 16, self.all), .qwen3Asr17B)
        XCTAssertEqual(model("ru", 16, self.all.filter { $0 != .gigaam }), .fluidParakeetPro)
    }

    func testAnEngineForOneLanguageTellsWhichLanguageTheUserSpeaks() throws {
        XCTAssertEqual(DashboardModelRecommendationPolicy.speechLanguage(settings: try self.settings(.gigaam)), "ru")
        XCTAssertEqual(DashboardModelRecommendationPolicy.speechLanguage(settings: try self.settings(.parakeetTDT)), "en")
        XCTAssertEqual(DashboardModelRecommendationPolicy.speechLanguage(settings: try self.settings(.whisperSmall, whisperLanguage: "de")), "de")
        XCTAssertNil(DashboardModelRecommendationPolicy.speechLanguage(settings: try self.settings(.whisperSmall)),
                     "A model that detects the language does not say which one it is")
    }

    /// Cohere v2 has no Russian, so the dashboard does not advertise it to somebody who dictates in Russian.
    func testCohereIsNotAdvertisedToARussianSpeaker() throws {
        let russian = DashboardModelRecommendationPolicy.speechLanguage(settings: try self.settings(.gigaam))
        XCTAssertFalse(DashboardModelRecommendationPolicy.canFeatureCohere(memoryBytes: self.bytes(64), language: russian, available: self.all))
        XCTAssertTrue(DashboardModelRecommendationPolicy.canFeatureCohere(memoryBytes: self.bytes(64), language: "en", available: self.all))
        XCTAssertTrue(DashboardModelRecommendationPolicy.canFeatureCohere(memoryBytes: self.bytes(64), language: nil, available: self.all))
        XCTAssertFalse(DashboardModelRecommendationPolicy.canFeatureCohere(memoryBytes: self.bytes(1), language: "en", available: self.all))
    }

    /// The filter names who made a model. FluidVoice's own models stay FluidVoice's in a differently named app.
    func testAMakerKeepsItsNameInTheProviderFilter() {
        for language in [PichiInterfaceLanguage.english, .russian] {
            PichiInterfaceLanguageOverride.run(language) {
                XCTAssertEqual(SpeechProviderFilter.nvidia.displayName, "FluidVoice / NVIDIA")
                XCTAssertEqual(SpeechProviderFilter.saluteDevices.displayName, "SaluteDevices")
                XCTAssertEqual(SpeechProviderFilter.bodhan.displayName, "Bodhan AI")
            }
        }
    }
}
