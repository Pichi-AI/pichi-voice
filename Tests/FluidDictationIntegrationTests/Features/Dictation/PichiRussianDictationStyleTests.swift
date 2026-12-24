@testable import FluidVoice_Debug
import XCTest

/// Pichi: the parent's writing styles know English abbreviations only, and most Pichi users dictate in Russian.
final class PichiRussianDictationStyleTests: XCTestCase {
    func testListItemsEndWithoutAPeriodExceptAfterRussianAbbreviations() {
        let dictated = "- Купить молоко.\n- Отчёт за 2026 г.\n- Вернуть 500 руб.\n1. Хлеб, сыр и др.\n2. Позвонить Ёжику."
        XCTAssertEqual(
            DictationTextStyle.formal.apply(to: dictated),
            "- Купить молоко\n- Отчёт за 2026 г.\n- Вернуть 500 руб.\n1. Хлеб, сыр и др.\n2. Позвонить Ёжику"
        )
    }

    func testTheOtherStylesReadRussianLikeEnglish() {
        XCTAssertEqual(DictationTextStyle.casual.apply(to: "Привет. Буду в пять."), "Привет. Буду в пять")
        XCTAssertEqual(DictationTextStyle.veryCasual.apply(to: "Привет, Ёжик! Буду в 5.30."), "привет ёжик буду в 5.30")
    }
}
