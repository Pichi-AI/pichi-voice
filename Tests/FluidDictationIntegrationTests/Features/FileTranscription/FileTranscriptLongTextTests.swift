import AppKit
@testable import FluidVoice_Debug
import XCTest

/// Pichi: a transcript of many hours is one text view. Correcting a word there must cost no more than its line.
@MainActor
final class FileTranscriptLongTextTests: XCTestCase {
    func testACorrectionTouchesOnlyItsLineAndKeepsThePlaceOfTheReader() throws {
        let sentence = "A long transcript with café, 日本語, and 👨‍👩‍👧‍👦.\n", rows = 4000
        let text = String(repeating: sentence, count: rows), row = sentence.utf16.count
        let frame = NSRect(x: 0, y: 0, width: 450, height: 600), id = UUID()
        let view = FileTranscriptScrollView(frame: frame), textView = view.transcriptView
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.contentView = nil; window.close() }
        func show(_ text: String) { view.display(entryID: id, text: text, font: .systemFont(ofSize: 14), color: .labelColor, inset: 16) }
        show(text)
        let storage = try XCTUnwrap(textView.textStorage), manager = try XCTUnwrap(textView.layoutManager)
        textView.onSave = { _, _ in nil }
        textView.configureInlineEditing(enabled: true, identity: "long", accentColor: .controlAccentColor, backgroundColor: .textBackgroundColor, textColor: .labelColor)

        let line = row * 40, word = NSRange(location: line + 2, length: 4)
        XCTAssertEqual((text as NSString).substring(with: word), "long")
        manager.ensureLayout(forCharacterRange: NSRange(location: 0, length: line * 2))
        view.contentView.scroll(to: NSPoint(x: 0, y: 700))
        XCTAssertEqual(view.contentView.bounds.origin.y, 700, "The reader is somewhere in the middle")
        var changed: [NSRange] = []
        let observer = NotificationCenter.default.addObserver(forName: NSTextStorage.didProcessEditingNotification, object: storage, queue: nil) {
            if let storage = $0.object as? NSTextStorage { changed.append(storage.editedRange) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        XCTAssertTrue(textView.beginInlineEdit(range: word))
        textView.cancelInlineEdit()
        show((text as NSString).replacingCharacters(in: word, with: "lengthy"))
        XCTAssertEqual(textView.string.utf16.count, text.utf16.count + 3)
        XCTAssertFalse(changed.isEmpty)
        XCTAssertTrue(changed.allSatisfy { $0.location >= line && NSMaxRange($0) <= line + row + 3 }, "\(changed)")
        XCTAssertEqual(view.contentView.bounds.origin.y, 700)
        XCTAssertLessThan(manager.firstUnlaidCharacterIndex(), text.utf16.count / 2, "The rest of the text is not laid out for one word")
    }
}
