@testable import FluidVoice_Debug
import XCTest

/// Pichi: the overlay names what happened to the text in the interface language.
@MainActor
final class DictationOverlayStatusTests: XCTestCase {
    func testAMessageThatWasNotSentIsExplainedInBothLanguages() {
        func status(_ didInsert: Bool, _ draft: Bool, _ language: PichiInterfaceLanguage) -> String {
            DictationAutoSendPolicy.unsentStatus(didInsert: didInsert, sendsExistingDraft: draft, language: language)
        }
        XCTAssertEqual(status(true, false, .english), "Text inserted, send skipped")
        XCTAssertEqual(status(false, true, .english), "Couldn't send")
        XCTAssertEqual(status(false, false, .english), "Couldn't insert or send")
        XCTAssertEqual(status(true, false, .russian), "Текст вставлен, но не отправлен")
        XCTAssertEqual(status(true, true, .russian), "Текст вставлен, но не отправлен", "The words are in the field either way")
        XCTAssertEqual(status(false, true, .russian), "Не удалось отправить")
        XCTAssertEqual(status(false, false, .russian), "Не удалось вставить и отправить")
        XCTAssertEqual(AppLocalization.text("Inserting", language: .russian, bundle: .main), "Вставка")
    }
}
