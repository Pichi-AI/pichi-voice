@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Pichi: Command Mode's image text that the user reads follows the interface language: the composer's
/// attach button help, the image picker prompt, the chat line for an image sent without text, and the
/// notice after a model turns down an image. Text only the model reads (system prompt, tool notes)
/// stays English.
final class CommandImageTextLocalizationTests: XCTestCase {
    func testComposerAndChatImageTextResolveInEnglishAndRussian() {
        let entries: [(key: String, russian: String)] = [
            ("The selected model can't view images", "Выбранная модель не принимает изображения"),
            ("Attach an image, or drop one here", "Прикрепите изображение или перетащите его сюда"),
            ("Choose an image to send with your message", "Выберите изображение, которое отправится вместе с сообщением"),
            ("Attached an image.", "Прикреплено изображение."),
        ]
        for entry in entries {
            XCTAssertEqual(AppLocalization.text(entry.key, language: .english, bundle: .main), entry.key)
            XCTAssertEqual(AppLocalization.text(entry.key, language: .russian, bundle: .main), entry.russian)
        }
    }

    func testUnsupportedImageNoticeKeepsTheModelNameVerbatim() {
        let key = "%@ can't view images, so I can't see your screen with it. Pick a model that supports images in Command Mode to use screenshots."
        let model = "gpt://synthetic-folder/text-only 100%"
        XCTAssertEqual(
            AppLocalization.format(key, language: .english, bundle: .main, arguments: [model]),
            "\(model) can't view images, so I can't see your screen with it. Pick a model that supports images in Command Mode to use screenshots."
        )
        XCTAssertEqual(
            AppLocalization.format(key, language: .russian, bundle: .main, arguments: [model]),
            "\(model) не принимает изображения, поэтому с этой моделью я не вижу ваш экран. "
                + "Чтобы пользоваться снимками экрана, выберите в режиме команд модель, которая принимает изображения."
        )
    }
}
