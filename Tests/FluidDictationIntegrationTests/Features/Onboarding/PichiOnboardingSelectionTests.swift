@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Pichi keeps its packaged Russian default on top of the parent's memory-based recommendation.
@MainActor
final class PichiOnboardingSelectionTests: XCTestCase {
    private let gib: UInt64 = 1024 * 1024 * 1024
    private let russianModels: [SettingsStore.SpeechModel] = [
        .gigaam, .parakeetTDT, .fluidParakeetMini, .fluidParakeetPico, .fluidParakeetPro,
    ]

    func testRussianOnboardingKeepsGigaAMFeaturedOnEveryMemorySize() throws {
        XCTAssertEqual(SettingsStore.SpeechModel.defaultModel, .gigaam, "The packaged Russian default selects GigaAM")
        let russian = VoiceEngineLanguageCatalog.routes(forLanguageID: "ru", availableModels: self.russianModels)
        let gigaam = try XCTUnwrap(russian.first)
        XCTAssertEqual(gigaam.model, .gigaam)
        for memory in [0, 8 * self.gib, 16 * self.gib, 64 * self.gib] {
            XCTAssertEqual(
                OnboardingModelRecommendation.defaultRoutes(forLanguageID: "ru", from: russian, memoryBytes: memory), [gigaam],
                "GigaAM stays featured for Russian at \(memory / self.gib) GB"
            )
        }

        // Without GigaAM the parent's recommendation applies to Russian unchanged.
        let parakeetOnly = VoiceEngineLanguageCatalog.routes(forLanguageID: "ru", availableModels: Array(self.russianModels.dropFirst()))
        XCTAssertEqual(
            OnboardingModelRecommendation.defaultRoutes(forLanguageID: "ru", from: parakeetOnly, memoryBytes: 16 * self.gib).map(\.model),
            [.fluidParakeetPro]
        )
        XCTAssertEqual(
            OnboardingModelRecommendation.defaultRoutes(forLanguageID: "ru", from: parakeetOnly, memoryBytes: 8 * self.gib).map(\.model),
            [.fluidParakeetMini]
        )
    }

    func testInitialSelectionKeepsTheStoredLanguageFirst() throws {
        let russian = VoiceEngineLanguageCatalog.routes(forLanguageID: "ru", availableModels: self.russianModels)
        let parakeet = try XCTUnwrap(russian.first { $0.model == .parakeetTDT })
        let selected = OnboardingModelRecommendation.initialSelection(
            storedLanguageID: "ru", storedRoutes: russian, defaultRoutes: russian, allRoutes: russian,
            isSelected: { $0.model == .parakeetTDT }
        )
        XCTAssertEqual(selected?.languageID, "ru")
        XCTAssertEqual(selected?.routeID, parakeet.id)

        // A saved model that does not fit the stored language leaves the featured recommendation chosen.
        let featured = OnboardingModelRecommendation.initialSelection(
            storedLanguageID: "ru", storedRoutes: russian, defaultRoutes: russian, allRoutes: russian,
            isSelected: { _ in false }
        )
        XCTAssertEqual(featured?.languageID, "ru")
        XCTAssertNil(featured?.routeID)
    }

    func testUnavailableStoredLanguageFallsBackToTheDefaultLanguage() throws {
        let russian = VoiceEngineLanguageCatalog.routes(forLanguageID: "ru", availableModels: self.russianModels)
        let english = VoiceEngineLanguage(id: "en", displayName: "English", aliases: [], isPopular: true)
        let german = VoiceEngineLanguage(id: "de", displayName: "German", aliases: [], isPopular: true)
        let englishParakeet = VoiceEngineLanguageRoute(language: english, model: .parakeetTDT, binding: .automatic)
        let germanApple = VoiceEngineLanguageRoute(language: german, model: .appleSpeech, binding: .appleSpeech(localeIdentifier: "de-DE"))
        // Catalog order puts other languages before Russian.
        let allRoutes = [englishParakeet, germanApple] + russian
        func selection(_ isSelected: (VoiceEngineLanguageRoute) -> Bool) -> (languageID: String, routeID: String?)? {
            OnboardingModelRecommendation.initialSelection(
                storedLanguageID: "zz", storedRoutes: [], defaultRoutes: russian, allRoutes: allRoutes, isSelected: isSelected
            )
        }

        // A model that serves many languages opens in the distribution's language, not the catalog's first one.
        let multilingual = selection { $0.model == .parakeetTDT }
        XCTAssertEqual(multilingual?.languageID, "ru")
        XCTAssertEqual(multilingual?.routeID, try XCTUnwrap(russian.first { $0.model == .parakeetTDT }).id)

        // The parent's search of every language still finds a saved route outside the default language.
        let savedGerman = selection { $0.id == germanApple.id }
        XCTAssertEqual(savedGerman?.languageID, "de")
        XCTAssertEqual(savedGerman?.routeID, germanApple.id)

        // Nothing fits: the default language opens with its featured recommendation.
        let fallback = selection { _ in false }
        XCTAssertEqual(fallback?.languageID, "ru")
        XCTAssertNil(fallback?.routeID)

        XCTAssertNil(OnboardingModelRecommendation.initialSelection(
            storedLanguageID: "zz", storedRoutes: [], defaultRoutes: [], allRoutes: [], isSelected: { _ in true }
        ))
    }
}
