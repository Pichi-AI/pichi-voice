import AppKit
@testable import FluidVoice_Debug
import SwiftUI
import XCTest

/// Pichi: the meeting notes editor's placeholder and VoiceOver label read in the interface language.
@MainActor
final class MeetingNotesEditorTextTests: XCTestCase {
    func testNotesEditorKeysResolveInRussianAndEnglish() {
        XCTAssertEqual(AppLocalization.text("Jot down notes", language: .russian, bundle: .main), "Записывайте заметки")
        XCTAssertEqual(AppLocalization.text("Meeting notes", language: .russian, bundle: .main), "Заметки встречи")
        XCTAssertEqual(AppLocalization.text("Jot down notes", language: .english, bundle: .main), "Jot down notes")
        XCTAssertEqual(AppLocalization.text("Meeting notes", language: .english, bundle: .main), "Meeting notes")
    }

    func testRussianEditorShowsTheRussianPlaceholderAndVoiceOverLabel() async throws {
        let original = getenv("PICHI_INTERFACE_LANGUAGE").map { String(cString: $0) }
        defer {
            if let original { setenv("PICHI_INTERFACE_LANGUAGE", original, 1) } else { unsetenv("PICHI_INTERFACE_LANGUAGE") }
        }
        setenv("PICHI_INTERFACE_LANGUAGE", PichiInterfaceLanguage.russian.rawValue, 1)

        let editor = MeetingMarkdownEditor(text: .constant(""), documentID: UUID())
        XCTAssertEqual(editor.placeholder, "Записывайте заметки")
        let host = NSHostingView(rootView: editor)
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 320, height: 200), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        let found = try await self.waitForNotesTextView(in: host)
        let textView = try XCTUnwrap(found, "The hosted editor never created its text view")
        XCTAssertEqual(textView.placeholder, "Записывайте заметки")
        XCTAssertEqual(textView.accessibilityPlaceholderValue(), "Записывайте заметки")
        XCTAssertEqual(textView.accessibilityLabel(), "Заметки встречи")
    }

    private func waitForNotesTextView(in root: NSView) async throws -> MeetingNotesTextView? {
        for _ in 0..<100 {
            root.layoutSubtreeIfNeeded()
            if let textView = Self.notesTextView(in: root) { return textView }
            RunLoop.main.run(until: Date().addingTimeInterval(0.002))
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        return nil
    }

    private static func notesTextView(in view: NSView) -> MeetingNotesTextView? {
        if let textView = view as? MeetingNotesTextView { return textView }
        for subview in view.subviews {
            if let found = self.notesTextView(in: subview) { return found }
        }
        return nil
    }
}
