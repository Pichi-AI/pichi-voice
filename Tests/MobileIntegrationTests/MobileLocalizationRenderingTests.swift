import Foundation
import XCTest
@testable import PichiVoiceMobile

final class MobileLocalizationRenderingTests: XCTestCase {
    private func locationSession() -> MeetingSession {
        var session = MeetingSession(configuration: .init(mode: .inRoom, title: "In-room meeting",
            microphone: .init(captureDeviceID: "synthetic", displayName: "Synthetic microphone"),
            timestampDefaultTitle: true), startedAt: Date(timeIntervalSince1970: 1_800_000_000),
            timebase: .init(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1))
        session.location = .init(latitude: 37.3317, longitude: -122.0301, horizontalAccuracy: 12,
            capturedAt: session.startedAt, addresses: ["en": "1 Example Street, Example City",
                "ru": "ул. Примерная, 1, Примерск"])
        return session
    }

    @MainActor
    func testNativeMeetingLocationFromControlledSimulator() async throws {
        #if targetEnvironment(simulator)
        guard ProcessInfo.processInfo.environment["PICHI_LOCATION_SIMULATOR_TEST"] == "1" else {
            throw XCTSkip("Opt-in: uses the controlled simulator location and Apple's network geocoder")
        }
        let startedAt = Date()
        let result = await MeetingLocationService().locate(startedAt: startedAt, languages: [.russian, .english])
        let location = try XCTUnwrap(result)
        XCTAssertEqual(location.latitude, 37.3317, accuracy: 0.005)
        XCTAssertEqual(location.longitude, -122.0301, accuracy: 0.005)
        XCTAssertNotNil(location.address(for: .russian))
        XCTAssertNotNil(location.address(for: .english))
        XCTAssertGreaterThanOrEqual(location.capturedAt.timeIntervalSince(startedAt), -5)
        #else
        throw XCTSkip("Physical location requests require separate runtime review")
        #endif
    }

    func testSavedLocationIsSeparateFromTheDefaultTitleWithoutChangingTranscriptLanguage() throws {
        let session = locationSession()
        XCTAssertEqual(session.displayTitle(language: .russian), "Запись")
        XCTAssertEqual(session.displayTitle(language: .english), "Recording")
        XCTAssertEqual(session.savedLocationLabel(language: .russian), "ул. Примерная, 1, Примерск")
        XCTAssertEqual(session.savedLocationLabel(language: .english), "1 Example Street, Example City")
        let restored = try JSONDecoder().decode(MeetingSession.self, from: JSONEncoder().encode(session))
        XCTAssertEqual(restored.location, session.location)
        XCTAssertEqual(restored.languageCode, session.languageCode)
        XCTAssertEqual(restored.title, session.title)
    }

    func testCustomAndLegacyTitlesDoNotBecomeAddresses() throws {
        var session = locationSession()
        session.defaultTitleBase = nil
        session.title = "Мой план Ёё / My plan"
        XCTAssertEqual(session.displayTitle(language: .russian), session.title)
        XCTAssertEqual(session.displayTitle(language: .english), session.title)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(session)) as? [String: Any])
        object.removeValue(forKey: "location")
        object.removeValue(forKey: "defaultTitleBase")
        let restored = try JSONDecoder().decode(MeetingSession.self,
            from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(restored.location)
        XCTAssertEqual(restored.displayTitle(language: .english), session.title)
    }

    func testMissingAddressUsesLocalizedFallbackWithoutStartOrAnotherLanguage() {
        var session = locationSession()
        session.location?.addresses.removeValue(forKey: "ru")
        // The installed catalog calls the in-room default Recording on iPhone and iPad.
        XCTAssertEqual(session.displayTitle(language: .russian), "Запись")
        XCTAssertFalse(session.displayTitle(language: .russian).contains("Example Street"))
        session.location = nil
        XCTAssertEqual(session.displayTitle(language: .english), "Recording")
    }

    func testMobileTitleLeavesTheStartToRowsAndPages() {
        var session = locationSession()
        XCTAssertTrue(["Запись", "Recording"].contains(session.mobileTitle), session.mobileTitle)
        XCTAssertEqual(session.displayTitle, session.mobileTitle)
        XCTAssertFalse(session.hasDistinctMobileTitle)
        XCTAssertNotNil(session.savedLocationLabel(language: AppLocalization.language))
        session.location = nil
        XCTAssertTrue(["Запись", "Recording"].contains(session.mobileTitle), session.mobileTitle)
        XCTAssertEqual(session.displayTitle, session.mobileTitle)
        XCTAssertFalse(session.hasDistinctMobileTitle)
        session.defaultTitleBase = nil
        session.title = "Мой план Ёё / My plan"
        XCTAssertEqual(session.mobileTitle, session.title)
        XCTAssertEqual(session.displayTitle, session.title)
        XCTAssertTrue(session.hasDistinctMobileTitle)
    }

    func testStoppingListEntryDoesNotSayStillRecordingOrAlreadySaved() {
        var session = locationSession()
        session.state = .stopping
        XCTAssertEqual(MobileMeetingStatus.listed(session, isWaiting: false), "Finishing recording…")
        XCTAssertEqual(AppLocalization.text("Finishing recording…", language: .russian, bundle: .main), "Завершение записи…")
        XCTAssertEqual(MobileMeetingStatus.listed(session, isWaiting: true), "Waiting")
        session.state = .recording
        XCTAssertEqual(MobileMeetingStatus.listed(session, isWaiting: false), "Recording")
        session.state = .completed
        XCTAssertNil(MobileMeetingStatus.listed(session, isWaiting: false))
    }

    func testFinishedRecordingWarnsAboutAudioWithoutText() throws {
        var session = locationSession()
        session.transcriptIsComplete = false
        for state in [MeetingSessionState.recording, .stopping, .processing] {
            session.state = state
            XCTAssertFalse(session.showsIncompleteTranscriptNotice, "\(state): the text is still arriving")
        }
        session.state = .completed
        XCTAssertTrue(session.showsIncompleteTranscriptNotice)
        XCTAssertEqual(AppLocalization.text("Some recorded audio was not transcribed.", language: .russian, bundle: .main),
                       "Часть записанного аудио не расшифрована.")
        // Without measured gaps the notice stands alone; with them it names how much is missing.
        XCTAssertNil(MeetingTranscriptExporter.coverageDescription(in: session, language: .russian))
        session.transcriptCoverageGaps = [.init(trackID: UUID(), start: 2, end: 5, reason: .processingFailed)]
        let detail = try XCTUnwrap(MeetingTranscriptExporter.coverageDescription(in: session, language: .russian))
        XCTAssertTrue(detail.contains("3,0 с"), detail)
        // A later retry that covered everything takes the warning away.
        session.transcriptIsComplete = true
        XCTAssertFalse(session.showsIncompleteTranscriptNotice)
    }

    func testTranscribingAgainAsksInBothLanguagesBeforeItReplacesEdits() {
        let question = MobileRecordingConfirmation.transcript(locationSession())
        XCTAssertEqual(question.message,
                       "The saved audio is transcribed again. The new text replaces this transcript, including your edits and speaker names.")
        XCTAssertEqual(AppLocalization.text(question.title, language: .russian, bundle: .main), "Повторить расшифровку")
        XCTAssertEqual(AppLocalization.text(question.action, language: .russian, bundle: .main), "Распознать")
        XCTAssertEqual(AppLocalization.text(question.message, language: .russian, bundle: .main),
                       "Сохранённое аудио будет расшифровано заново. Новый текст заменит эту расшифровку вместе с вашими правками и именами участников.")
        // The three questions of the page stay distinct: none promises what another one removes.
        let questions = [question, .audio(locationSession()), .meeting(locationSession())]
        XCTAssertEqual(Set(questions.map(\.message)).count, 3)
        XCTAssertEqual(Set(questions.map(\.action)).count, 3)
    }

    func testFinishedRecordingWithoutTextExplainsWhyInBothLanguages() {
        func segment(_ text: String, echo: Bool = false) -> MeetingTranscriptSegment {
            var value = MeetingTranscriptSegment(id: UUID(), start: .init(value: 0, timescale: 1),
                end: .init(value: 1, timescale: 1), sourceTrackID: UUID(), speakerID: nil, text: text,
                revision: 0, status: .final, overlap: .none, completeness: .complete)
            value.isLikelyEcho = echo
            return value
        }
        var session = locationSession()
        session.state = .processing
        XCTAssertNil(session.missingTranscriptReason, "The text is still arriving")
        session.state = .completed
        XCTAssertFalse(session.hasTranscriptText)
        XCTAssertEqual(session.missingTranscriptReason,
                       "There is no transcript text or saved audio available for this recording.")
        session.transcriptSegments = [segment(" \n"), segment("Only an echo", echo: true)]
        XCTAssertFalse(session.hasTranscriptText, "Copy and export would be empty")
        session.retention.audioDeletedAt = Date()
        XCTAssertEqual(session.missingTranscriptReason,
                       "No transcript text is available. The captured audio has been deleted.")
        for key in ["No transcript text", "Your captured audio is preserved",
                    "There is no transcript text or saved audio available for this recording.",
                    "No transcript text is available. The captured audio has been deleted."] {
            XCTAssertNotEqual(AppLocalization.text(key, language: .russian, bundle: .main), key)
        }
        session.transcriptSegments.append(segment("Ёжик"))
        XCTAssertTrue(session.hasTranscriptText)
        XCTAssertNil(session.missingTranscriptReason)
    }

    func testPlaceMetadataKeepsGeneratedLanguageAndRespectsMissingOrConcealedLocations() {
        var session = locationSession()
        session.automaticTitle = .init(algorithmVersion: MeetingAutomaticTitle.supportedAlgorithmVersion,
            candidateID: "discussion__questions", localizationKey: "Discussion of questions",
            previousTitle: session.title, previousDefaultTitleBase: session.defaultTitleBase, languageCode: "ru")
        XCTAssertEqual(session.displayTitle(language: .english), "Обсуждение вопросов")
        XCTAssertEqual(session.savedLocationLabel(language: .english), "1 Example Street, Example City")
        XCTAssertEqual(session.displayTitle(language: .russian), "Обсуждение вопросов")
        XCTAssertEqual(session.savedLocationLabel(language: .russian), "ул. Примерная, 1, Примерск")
        session.location?.addresses.removeValue(forKey: "ru")
        XCTAssertNil(session.savedLocationLabel(language: .russian), "An unavailable localized address is never borrowed from another language")
        session.location = nil
        XCTAssertNil(session.savedLocationLabel(language: .english), "Geolocation off or legacy records add no empty place row")
        session = locationSession()
        session.requiresEncryptedPersistence = true
        XCTAssertTrue(session.isLocalContentConcealed)
        XCTAssertNil(session.savedLocationLabel(language: .english), "A separate metadata reader cannot expose a concealed place")
    }

    func testWarmedCatalogKeepsPreferenceAndExplicitLocaleChangesLive() throws {
        let suite = "MobileLocalizationRenderingTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("auto", forKey: "WhisperLanguage")
        for _ in 0..<3 {
            for (language, expected) in [(PichiInterfaceLanguage.russian, "Настройки"), (.english, "Settings")] {
                language.persist(in: defaults)
                let current = PichiInterfaceLanguage.stored(in: defaults)
                XCTAssertEqual(current, language)
                XCTAssertEqual(AppLocalization.text("Settings", language: current, bundle: .main), expected)
                XCTAssertEqual(AppLocalization.text("Settings", locale: language.locale), expected)
                XCTAssertEqual(defaults.string(forKey: "WhisperLanguage"), "auto")
            }
        }
        defaults.set("unsupported", forKey: PichiInterfaceLanguage.defaultsKey)
        XCTAssertEqual(PichiInterfaceLanguage.stored(in: defaults), .russian)
        XCTAssertEqual(AppLocalization.text("missing.semantic.key", language: .russian, bundle: .main,
            defaultValue: "Fallback copy"), "Fallback copy")
        let userText = "Settings [user transcript] Москва https://example.invalid"
        XCTAssertEqual(AppLocalization.text(userText, language: .russian, bundle: .main), userText)
    }

    func testInstalledResourcePlansSupportConcurrentLanguages() async {
        let results = await withTaskGroup(of: Bool.self, returning: [Bool].self) { group in
            for index in 0..<16 {
                group.addTask {
                    let language: PichiInterfaceLanguage = index.isMultiple(of: 2) ? .russian : .english
                    let expected = index.isMultiple(of: 2) ? "Настройки" : "Settings"
                    return AppLocalization.text("Settings", language: language, bundle: .main) == expected
                }
            }
            var results: [Bool] = []
            for await result in group { results.append(result) }
            return results
        }
        XCTAssertEqual(results.count, 16)
        XCTAssertTrue(results.allSatisfy { $0 })
    }
}
