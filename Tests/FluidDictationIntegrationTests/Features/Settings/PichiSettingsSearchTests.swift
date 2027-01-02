@testable import FluidVoice_Debug
import XCTest

/// Pichi: every row on the Settings pages can be found by its own name, in English and Russian, and a
/// row that is not on the page is not offered.
@MainActor
final class PichiSettingsSearchTests: XCTestCase {
    private func withLanguage(_ language: PichiInterfaceLanguage, _ body: () throws -> Void) rethrows {
        let original = getenv("PICHI_INTERFACE_LANGUAGE").map { String(cString: $0) }
        defer {
            if let original { setenv("PICHI_INTERFACE_LANGUAGE", original, 1) } else { unsetenv("PICHI_INTERFACE_LANGUAGE") }
        }
        setenv("PICHI_INTERFACE_LANGUAGE", language.rawValue, 1)
        try body()
    }

    private func availability(accessibility: Bool = true, season: SeasonalTheme.Kind? = nil) -> SettingsSearchAvailability {
        SettingsSearchAvailability(
            microphoneAuthorized: true,
            accessibilityEnabled: accessibility,
            savesTranscriptionHistory: true,
            savesAudioWithTranscriptionHistory: true,
            overlayAtBottom: true,
            dictationScreenContextAvailable: true,
            seasonalTheme: season
        )
    }

    private func first(_ query: String) -> SettingsSearchTarget? {
        SettingsSearchIndex.results(for: query, availability: self.availability()).first?.target
    }

    func testBrowserExtensionSearchOpensTheVisibleMeetingIntegrationsSection() {
        let target = SettingsSearchTarget.meetingIntegrations
        XCTAssertEqual(target.section, .fluidMeet)
        self.withLanguage(.english) {
            for term in ["Install in Chrome", "Chrome Web Store", "browser extension", "Telemost"] {
                XCTAssertEqual(self.first(term), target, term)
            }
        }
        self.withLanguage(.russian) {
            for term in ["расширение", "Хром", "браузер", "Установить в Chrome", "Телемост"] {
                XCTAssertEqual(self.first(term), target, term)
            }
        }
    }

    func testOnlyProductLabelsAreTranslatedInSearchAndMeetingPrompts() {
        let title = SettingsSearchIndex.title(for: .accentColor)
        let setting = AppSearchHit(kind: .settings, target: .settings(.accentColor), title: title, snippet: "", date: nil)
        let note = AppSearchHit(kind: .history, target: .history(UUID()), title: title, snippet: "", date: nil)
        self.withLanguage(.russian) {
            XCTAssertEqual(AppSearchResultsView.displayTitle(setting), "Акцентный цвет")
            XCTAssertEqual(AppSearchResultsView.displayTitle(note), "Accent Color")
            XCTAssertEqual(MeetingDetectionPromptController.promptTitle(nil), "Записать эту встречу?")
            XCTAssertEqual(MeetingDetectionPromptController.promptTitle("Record this meeting?"), "Record this meeting?")
        }
        self.withLanguage(.english) {
            XCTAssertEqual(AppSearchResultsView.displayTitle(setting), "Accent Color")
            XCTAssertEqual(MeetingDetectionPromptController.promptTitle(nil), "Record this meeting?")
        }
    }

    func testRowsPichiAddedAreFoundByTheirNames() {
        self.withLanguage(.english) {
            XCTAssertEqual(self.first("interface language"), .interfaceLanguage)
            XCTAssertEqual(self.first("appearance"), .appearance)
            XCTAssertEqual(self.first("brand package"), .appearance)
            XCTAssertEqual(self.first("meeting overlay"), .meetingOverlay)
            XCTAssertEqual(self.first("animate overlay closing"), .overlayClosingAnimation)
            for query in ["ai agents", "mcp", "claude", "codex"] { XCTAssertEqual(self.first(query), .agents, query) }
        }
        self.withLanguage(.russian) {
            XCTAssertEqual(self.first("язык интерфейса"), .interfaceLanguage)
            XCTAssertEqual(self.first("оформление"), .appearance)
            XCTAssertEqual(self.first("индикатор встречи"), .meetingOverlay)
            XCTAssertEqual(self.first("анимация закрытия индикатора"), .overlayClosingAnimation)
            for query in ["ии-агенты", "агент", "mcp"] { XCTAssertEqual(self.first(query), .agents, query) }
        }
    }

    /// The search opens the page of the result, so the page must be the one that shows the row.
    func testRowsPichiAddedOpenThePageThatShowsThem() {
        XCTAssertEqual(SettingsSearchTarget.interfaceLanguage.section, .general)
        XCTAssertEqual(SettingsSearchTarget.appearance.section, .general)
        XCTAssertEqual(SettingsSearchTarget.meetingOverlay.section, .overlay)
        XCTAssertEqual(SettingsSearchTarget.overlayClosingAnimation.section, .experimental)
        XCTAssertEqual(SettingsSearchTarget.agents.section, .agents)
    }

    /// These rows appear on the Dictation page only with Accessibility access.
    func testRowsHiddenWithoutAccessibilityAreNotOffered() {
        for (query, target) in [
            ("Hold Space to Mute", SettingsSearchTarget.holdSpaceToMute),
            ("Transcription Sounds", .transcriptionSounds),
        ] {
            XCTAssertEqual(self.first(query), target)
            let hidden = SettingsSearchIndex.results(for: query, availability: self.availability(accessibility: false))
            XCTAssertFalse(hidden.contains { $0.target == target }, query)
        }
    }

    func testSeasonalSearchUsesTheVisibleRussianTitleOnlyInSeason() {
        self.withLanguage(.russian) {
            for (season, target) in [(SeasonalTheme.Kind.snow, SettingsSearchTarget.snowfall), (.summer, .summerSun)] {
                let key = SettingsSearchIndex.title(for: target)
                let query = AppLocalization.text(key)
                XCTAssertNotEqual(query, key)
                let match = SettingsSearchIndex.results(for: query, availability: self.availability(season: season)).first
                XCTAssertEqual(match?.target, target)
                XCTAssertEqual(match?.section, .general)
                let hidden = SettingsSearchIndex.results(for: query, availability: self.availability())
                XCTAssertFalse(hidden.contains { $0.target == target })
            }
        }
    }

    func testTypingErrorsPreserveRankingAndExactLabelsAcrossLanguages() {
        self.withLanguage(.english) {
            XCTAssertEqual(self.first("clipbord"), .copyToClipboard)
            XCTAssertEqual(self.first("interface languae"), .interfaceLanguage)
            XCTAssertEqual(self.first("interfacelanguae"), .interfaceLanguage)
            XCTAssertNil(self.first("zzz"))
        }
        self.withLanguage(.russian) {
            XCTAssertEqual(self.first("язык интерфейа"), .interfaceLanguage)
            XCTAssertEqual(self.first("interface language"), .interfaceLanguage)
        }
    }

    func testIntegrationsUseOneRowAndNameNoExportThatIsNotOffered() {
        for language in [PichiInterfaceLanguage.english, .russian] {
            self.withLanguage(language) {
                XCTAssertFalse(MeetingExporter.shared.offersDestinations)
                for query in ["Obsidian", "Markdown"] {
                    XCTAssertTrue(SettingsSearchIndex.results(for: query, availability: self.availability()).isEmpty, query)
                }
                for query in ["Google Meet", "Chrome Web Store"] {
                    let matches = SettingsSearchIndex.results(for: query, availability: self.availability())
                    XCTAssertEqual(matches.first?.target, .meetingIntegrations, query)
                    let title = SettingsSearchIndex.title(for: .meetingIntegrations)
                    let hit = AppSearchHit(kind: .settings, target: .settings(.meetingIntegrations), title: title, snippet: "", date: nil)
                    XCTAssertEqual(AppSearchResultsView.displayTitle(hit), language == .english ? "Integrations" : "Интеграции")
                    XCTAssertEqual(matches.filter { $0.target == .meetingIntegrations }.count, 1, query)
                }
            }
        }
    }

    func testRussianSynonymsFindRowsNamedDifferently() {
        self.withLanguage(.russian) {
            XCTAssertEqual(self.first("порт"), .localAPI)
            XCTAssertEqual(self.first("палитра"), .accentColor)
            XCTAssertEqual(self.first("окно курсор"), .dictationScreenContext)
        }
    }
}
