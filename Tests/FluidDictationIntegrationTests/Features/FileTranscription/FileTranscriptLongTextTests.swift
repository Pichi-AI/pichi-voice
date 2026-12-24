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

    /// A Mac with a mouse always shows the scroll bar. The player at the lower edge makes the page lower, and no word moves for it.
    func testALowerPageMovesNoWordBesideABarThatAlwaysShows() throws {
        let sentence = "A long transcript with café, 日本語 and words that go on to a second line, or to a third one.\n"
        let frame = NSRect(x: 0, y: 0, width: 450, height: 600)
        let view = FileTranscriptScrollView(frame: frame), textView = view.transcriptView, page = NSView(frame: frame)
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = page
        page.addSubview(view)
        defer { window.contentView = nil; window.close() }
        view.scrollerStyle = .legacy
        view.display(entryID: UUID(), text: String(repeating: sentence, count: 1500), font: .systemFont(ofSize: 14), color: .labelColor, inset: 16)
        let manager = try XCTUnwrap(textView.layoutManager), container = try XCTUnwrap(textView.textContainer)
        manager.ensureLayout(for: container)
        XCTAssertEqual(view.verticalScroller?.isHidden, false)
        XCTAssertEqual(container.size.width, 450 - 32, "The bar stands in the margin of the text")
        var laidOutAnew = false
        textView.postsFrameChangedNotifications = true
        let observer = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: textView, queue: nil) { _ in
            MainActor.assumeIsolated { if textView.frame.width != 450 { laidOutAnew = true } }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        for place in [0.5, 0.97] {
            view.frame = frame
            view.contentView.scroll(to: NSPoint(x: 0, y: (textView.frame.height * place).rounded()))
            view.reflectScrolledClipView(view.contentView)
            func shownWord() -> Int { textView.characterIndexForInsertion(at: NSPoint(x: 100, y: textView.visibleRect.minY + 200)) }
            let word = shownWord(), top = view.contentView.bounds.minY
            for height in [550.0, 600.0] {
                view.setFrameSize(NSSize(width: 450, height: height))
                XCTAssertEqual(shownWord(), word, "\(height) high at \(place)")
                XCTAssertEqual(view.contentView.bounds.minY, top, "\(height) high at \(place)")
            }
        }
        XCTAssertFalse(laidOutAnew, "A narrower page breaks every line anew")
    }

    /// A page wider by exactly that bar: AppKit asks for the width the text already has, and the text has to learn of it all the same.
    func testAPageWiderByExactlyTheBarGivesTheTextItsWidth() throws {
        let view = FileTranscriptScrollView(frame: NSRect(x: 0, y: 0, width: 450, height: 600))
        view.scrollerStyle = .legacy
        view.display(entryID: UUID(), text: String(repeating: "A line of a transcript.\n", count: 200), font: .systemFont(ofSize: 14), color: .labelColor, inset: 16)
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.verticalScroller?.isHidden, false)
        let bar = try XCTUnwrap(view.verticalScroller).frame.width
        XCTAssertGreaterThan(bar, 0)
        for width in [450 + bar, 450 + 2 * bar, 450 + bar, 450] {
            view.setFrameSize(NSSize(width: width, height: 600))
            XCTAssertEqual(view.transcriptView.textContainer?.size.width, width - 32, "The page is \(width) wide")
        }
    }
}
