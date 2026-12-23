@testable import FluidVoice_Debug
import AppKit
import SwiftUI
import XCTest

/// Pichi: a notice over other apps has a short note beside its buttons. Russian words are longer, and a note cut after
/// a few letters says nothing, so it takes a line of its own when it does not fit beside them.
@MainActor
final class PichiNoticeCardsTests: XCTestCase {
    private typealias Failure = DeliveryFailureOverlayController.Kind
    private var showedAlerts = true

    override func setUp() async throws {
        try await super.setUp()
        PichiHostedAccessibility.turnOn(for: self)
        self.showedAlerts = SettingsStore.shared.showMicrophoneChangeAlerts
        SettingsStore.shared.showMicrophoneChangeAlerts = true
    }

    override func tearDown() async throws {
        DeliveryFailureOverlayController.shared.hide()
        MicrophoneChangeOverlayController.shared.hide()
        SettingsStore.shared.showMicrophoneChangeAlerts = self.showedAlerts
        try await super.tearDown()
    }

    /// The free edge at the left and right of a card.
    private static let padding: CGFloat = 14

    private struct Card {
        let window: NSRect
        let note: NSRect
        let buttons: [NSRect]
    }

    /// The card on screen that says all of this, once it has grown to its size: it appears a little smaller.
    private func card(title: String, note: String, buttons: [String], line: UInt) async throws -> Card {
        var last: Card?
        for _ in 0..<150 {
            for window in NSApp.windows where window.isVisible && window is NSPanel {
                guard let content = window.contentView, !AccessibilityTree.plainTexts(title, under: content).isEmpty,
                      let text = AccessibilityTree.plainTexts(note, under: content).first else { continue }
                let found = buttons.compactMap { AccessibilityTree.elements(labelled: $0, under: content).first }
                guard found.count == buttons.count else { continue }
                let card = Card(window: window.frame, note: AccessibilityTree.frame(of: text), buttons: found.map(AccessibilityTree.frame(of:)))
                if abs(card.note.minX - card.window.minX - Self.padding) < 0.5 { return card }
                last = card
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail(last.map { "“\(note)” does not start at the padding: \($0)" } ?? "No card with “\(title)”, “\(note)” and \(buttons)", line: line)
        throw CancellationError()
    }

    /// Compares in the interface language that is set while it runs.
    private func assertReadable(title: String, note: String, buttons: [String], line: UInt = #line) async throws {
        let names = buttons.map { AppBrand.text($0) }, text = AppBrand.text(note)
        let card = try await self.card(title: AppBrand.text(title), note: text, buttons: names, line: line)
        // The same text with all the room it wants.
        let whole = NSHostingView(rootView: Text(verbatim: text).font(.fluidSystem(size: 11)).fixedSize()).fittingSize
        let lines = max(1, (card.note.height / whole.height).rounded())
        XCTAssertGreaterThanOrEqual(card.note.width * lines + 1, whole.width, "“\(text)” is cut", line: line)
        for (name, frame) in zip(names, card.buttons) {
            XCTAssertTrue(card.window.insetBy(dx: Self.padding - 0.5, dy: 0).contains(frame), "\(name) leaves the card: \(frame) in \(card.window)", line: line)
            XCTAssertFalse(frame.insetBy(dx: 1, dy: 1).intersects(card.note), "\(name) covers the note", line: line)
        }
    }

    func testEveryDeliveryCardShowsItsNoteAndButtonsWhole() async throws {
        let kinds: [Failure] = [.noEditableTarget, .pasteNotLanded, .pasteUnverified, .accessibilityNotTrusted, .partialInsertion,
                                .commandNotSent("The previous command is still running")]
        for language in [PichiInterfaceLanguage.russian, .english] {
            try await PichiInterfaceLanguageOverride.run(language) {
                for kind in kinds {
                    DeliveryFailureOverlayController.shared.show(kind: kind, transcript: "Подготовьте, пожалуйста, смету до пятницы и пришлите её всем")
                    try await self.assertReadable(title: kind.title, note: kind.footnote,
                                                  buttons: ["Copy transcript"] + (kind.offersAccessibilitySettings ? ["Open Settings"] : []))
                }
            }
        }
    }

    func testEveryMicrophoneNoticeShowsItsNoteAndButtonsWhole() async throws {
        let notices: [(MicrophoneChangeNotice, title: String, note: String)] = [
            (.init(previousName: "MacBook Pro", currentName: "Studio", presentation: .activeChange),
             "Microphone changed", "FluidVoice confirmed this microphone is capturing audio."),
            (.init(previousName: "MacBook Pro", currentName: "Studio", presentation: .selectionChange),
             "Microphone changed", "FluidVoice selected this microphone for capture."),
            (.init(previousName: nil, currentName: "Studio", presentation: .startupSelection),
             "Microphone selected", "FluidVoice will try this microphone first when you dictate."),
            (.init(previousName: "Studio", currentName: nil, presentation: .activeChange),
             "Microphone unavailable", "Choose an available microphone in Settings."),
        ]
        for language in [PichiInterfaceLanguage.russian, .english] {
            try await PichiInterfaceLanguageOverride.run(language) {
                for (notice, title, note) in notices {
                    MicrophoneChangeOverlayController.shared.show(notice)
                    try await self.assertReadable(title: title, note: note, buttons: ["Do not show again", "Settings"])
                }
            }
        }
    }

    func testACardQuotesTheTextTheWayTheLanguageDoes() async throws {
        for (language, quoted) in [(PichiInterfaceLanguage.russian, "«Отправьте смету»"), (.english, "“Отправьте смету”")] {
            try await PichiInterfaceLanguageOverride.run(language) {
                DeliveryFailureOverlayController.shared.show(kind: .noEditableTarget, transcript: " Отправьте смету ")
                _ = try await self.card(title: AppBrand.text("No text field focused"), note: quoted, buttons: [AppBrand.text("Copy transcript")], line: #line)
            }
        }
    }

    func testAShortNoteStaysBesideTheButton() async throws {
        try await PichiInterfaceLanguageOverride.run(.english) {
            DeliveryFailureOverlayController.shared.show(kind: .noEditableTarget, transcript: "Send the estimate by Friday")
            let card = try await self.card(title: "No text field focused", note: "Your transcript is saved.", buttons: ["Copy transcript"], line: #line)
            XCTAssertEqual(card.note.midY, try XCTUnwrap(card.buttons.first).midY, accuracy: 2)
        }
    }
}
