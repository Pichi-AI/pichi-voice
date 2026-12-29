import AppKit
@testable import FluidVoice_Debug
import SwiftUI
import XCTest

/// Pichi: the editor that meetings and file transcripts share with the dictation history, driven the way a person
/// drives it: with the pointer, with the keyboard and with VoiceOver.
@MainActor
final class CorrectableTranscriptTextTests: XCTestCase {
    @MainActor private final class Model: ObservableObject {
        @Published var text = "Let us start with queue books today."
        @Published var identity = "first"
        @Published var documentID: UUID?
        @Published var width: CGFloat?
        @Published var theme = AppTheme.light
        @Published var isEnabled = true
        @Published var savingEnabled = true
        @Published var usesOwnerMenu = false
        @Published var editRequest = 0
        @Published var status: TranscriptCorrectionStatus?
        @Published var isShown = true
        @Published var teachesDictionary = true
        /// What the page tells of refused words whose field is gone.
        var lost: [String] = []
        var closes = 0
        /// Why the next corrections are refused, as a store tells it.
        var refusal: String?
        /// While true, storing a correction takes until it is set to false.
        var isStoring = false
        private(set) var saved: [String] = []
        var begins = 0
        var ends = 0
        /// Moves the text down, as a page does when something opens above it.
        @Published var inset: CGFloat = 0
        /// A player without any sound, in place of the page's own.
        @Published var hasSound = false
        var played: [String] = []
        var isPlayerOpen = false
        var isPlaying = false
        /// A dictation or a recording runs.
        var isHeard = false

        var sound: TranscriptSound? {
            guard self.hasSound else { return nil }
            return TranscriptSound(
                play: { range in
                    self.played.append((self.text as NSString).substring(with: range))
                    (self.isPlayerOpen, self.isPlaying) = (true, true)
                },
                setPaused: { isPaused in
                    guard self.isPlayerOpen, self.isPlaying == isPaused else { return false }
                    self.isPlaying = !isPaused
                    return true
                },
                isPlayerOpen: { self.isPlayerOpen },
                closePlayer: { (self.isPlayerOpen, self.isPlaying) = (false, false) },
                isHeard: { self.isHeard }
            )
        }

        func save(_ edit: DictionaryInlineTextEdit, _ replacement: String) async -> String? {
            while self.isStoring { try? await Task.sleep(for: .milliseconds(10)) }
            if let refusal = self.refusal { return refusal }
            self.saved.append("\(edit.heardText) > \(replacement)")
            self.text = edit.replacing(with: replacement) ?? self.text
            return nil
        }
    }

    private struct Page: View {
        @ObservedObject var model: Model

        var body: some View {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    TextField("", text: .constant("before")).frame(width: 200)
                    Button("Close") { self.model.closes += 1 }.keyboardShortcut(.cancelAction)
                }
                if self.model.isShown {
                    CorrectableTranscriptText(
                        text: self.model.text, identity: self.model.identity, documentID: self.model.documentID, isEnabled: self.model.isEnabled,
                        savingEnabled: self.model.savingEnabled, usesOwnerMenu: self.model.usesOwnerMenu,
                        editRequest: self.model.editRequest, teachesDictionary: self.model.teachesDictionary,
                        sound: self.model.sound, status: self.$model.status,
                        onBegin: { self.model.begins += 1; return true }, onEnd: { self.model.ends += 1 },
                        onLoseDraft: { self.model.lost.append($0) }, save: self.model.save
                    )
                    .frame(width: self.model.width)
                    .padding(.top, self.model.inset)
                }
                Spacer(minLength: 0)
            }
            .padding(20)
            .environment(\.theme, self.model.theme)
        }
    }

    private var profile: PichiMeetingGuestProfile?

    override func setUp() async throws {
        try await super.setUp()
        self.profile = try PichiMeetingGuestProfile()
    }

    override func tearDown() async throws {
        self.profile?.restore()
        try await super.tearDown()
    }

    private func open(_ model: Model) async throws -> (host: PichiMeetingUIHost, text: DictionarySelectableTextView) {
        let host = PichiMeetingUIHost(Page(model: model), size: NSSize(width: 700, height: 300))
        self.addTeardownBlock { @MainActor in host.close() }
        await host.settle(timeout: 3) { host.transcript(showing: model.text) != nil }
        let text = try XCTUnwrap(host.transcript(showing: model.text), host.dump())
        text.pasteboard = NSPasteboard(name: .init("ai.pichi.tests.correction.\(UUID().uuidString)"))
        self.addTeardownBlock { @MainActor in text.pasteboard.releaseGlobally() }
        return (host, text)
    }

    /// One event of the mouse, where a click or a whole drag would say too much.
    private func send(_ type: NSEvent.EventType, at point: NSPoint, modifiers: NSEvent.ModifierFlags = [], to host: PichiMeetingUIHost) throws {
        host.window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: point, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: host.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)))
    }

    private func tip(_ sentences: String...) -> String {
        sentences.map { AppLocalization.text($0) }.joined(separator: " ")
    }

    private func enterPointer(_ text: DictionarySelectableTextView, in host: PichiMeetingUIHost) throws {
        text.mouseEntered(with: try XCTUnwrap(NSEvent.enterExitEvent(
            with: .mouseEntered, location: host.center(of: text), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: host.window.windowNumber, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil)))
    }

    /// The check mark and the cross beside the field.
    private func buttons(of text: DictionarySelectableTextView, in host: PichiMeetingUIHost) -> [NSButton] {
        host.descendants(NSButton.self, in: text).sorted { host.center(of: $0).x < host.center(of: $1).x }
    }

    // MARK: - Pointer

    func testADoubleClickedWordIsCorrectedWhereItStands() async throws {
        let model = Model(), (host, text) = try await self.open(model)
        host.movePointer(to: try host.point(of: "today", in: text))
        XCTAssertNil(host.correctionField, "Pointing only highlights the word")
        let field = try await host.openCorrection(of: "today", in: text)
        XCTAssertEqual(field.stringValue, "today")
        XCTAssertNotNil(field.currentEditor(), "Typing goes to the field at once")
        XCTAssertEqual(model.begins, 1)
        try host.type("tomorrow", into: field)
        host.pressReturn()
        await host.settle(timeout: 2) { host.correctionField == nil }
        XCTAssertNil(host.correctionField)
        XCTAssertEqual(model.saved, ["today > tomorrow"])
        XCTAssertEqual(text.string, "Let us start with queue books tomorrow.")
        XCTAssertEqual(model.ends, 1)
    }

    func testADraggedPhraseOpensInOneFieldAndTheCheckMarkSavesIt() async throws {
        let model = Model(), (host, text) = try await self.open(model)
        host.drag(from: try host.point(of: "queue", in: text), to: try host.point(of: "books", in: text))
        await host.settle(timeout: 2) { host.correctionField != nil }
        let field = try XCTUnwrap(host.correctionField, host.dump())
        XCTAssertEqual(field.stringValue, "queue books")
        try host.type("QuickBooks", into: field)
        let buttons = self.buttons(of: text, in: host)
        XCTAssertEqual(buttons.count, 2)
        host.click(host.center(of: try XCTUnwrap(buttons.first)))
        await host.settle(timeout: 2) { host.correctionField == nil }
        XCTAssertEqual(model.saved, ["queue books > QuickBooks"])
        XCTAssertEqual(text.string, "Let us start with QuickBooks today.")
    }

    /// A file's transcript can last for hours, so it scrolls by itself. A correction leaves the reader where they are.
    func testALongTranscriptIsCorrectedWithoutLosingThePlace() async throws {
        let model = Model()
        model.documentID = UUID()
        model.text = (1...300).map { "Line \($0) is about queue books and other things that take more than one line of this page." }.joined(separator: "\n")
        let (host, text) = try await self.open(model)
        text.scrollRangeToVisible((text.string as NSString).range(of: "Line 150 "))
        await host.settle(timeout: 0.3)
        let place = try host.point(of: "Line 149", in: text)
        let field = try await host.openCorrection(of: "150", in: text)
        try host.type("one hundred and fifty", into: field)
        host.pressReturn()
        await host.settle(timeout: 2) { host.correctionField == nil }
        XCTAssertEqual(model.saved, ["150 > one hundred and fifty"])
        XCTAssertEqual(text.string, model.text)
        XCTAssertEqual(try host.point(of: "Line 149", in: text).y, place.y, accuracy: 1, "The words around it stay where they are")
    }

    /// The keys that scroll any other text scroll this one too. The arrows alone choose words.
    func testTheScrollingKeysReadALongTranscript() async throws {
        let model = Model()
        model.documentID = UUID()
        model.text = (1...300).map { "Line \($0) is about queue books." }.joined(separator: "\n")
        let (host, text) = try await self.open(model)
        let page = try XCTUnwrap(text.enclosingScrollView)
        XCTAssertEqual(text.frame.origin, .zero, "The first line keeps its distance from the edge")
        XCTAssertEqual(page.documentVisibleRect.origin, .zero)
        XCTAssertTrue(host.window.makeFirstResponder(text))
        /// The numbers of the first and the last line in sight.
        func sight() throws -> ClosedRange<Int> {
            let manager = try XCTUnwrap(text.layoutManager), container = try XCTUnwrap(text.textContainer)
            let area = page.documentVisibleRect.offsetBy(dx: -text.textContainerOrigin.x, dy: -text.textContainerOrigin.y)
            let shown = manager.characterRange(forGlyphRange: manager.glyphRange(forBoundingRect: area, in: container), actualGlyphRange: nil)
            func line(at place: Int) -> Int { (text.string as NSString).substring(to: place).components(separatedBy: "\n").count }
            return line(at: shown.location)...line(at: max(shown.location, NSMaxRange(shown) - 1))
        }
        let start = try sight(), command: NSEvent.ModifierFlags = [.function, .numericPad, .command]
        XCTAssertEqual(start.lowerBound, 1)
        for (key, code, characters, flags, isThere) in [
            ("Page down", 121, "\u{F72D}", .function, { $0.lowerBound > 5 && $0.lowerBound <= start.upperBound + 1 }),
            ("Page up", 116, "\u{F72C}", .function, { $0.lowerBound == 1 }),
            ("End", 119, "\u{F72B}", .function, { $0.upperBound == 300 }),
            ("Home", 115, "\u{F729}", .function, { $0.lowerBound == 1 }),
            ("Command with down", 125, "\u{F701}", command, { $0.upperBound == 300 }),
            ("Command with up", 126, "\u{F700}", command, { $0.lowerBound == 1 }),
        ] as [(String, UInt16, String, NSEvent.ModifierFlags, (ClosedRange<Int>) -> Bool)] {
            host.press(code, characters, modifiers: flags)
            await host.settle(timeout: 3) { (try? sight()).map(isThere) == true }
            await host.settle(timeout: 0.5)
            let now = try sight()
            XCTAssertTrue(isThere(now), "\(key): \(now)")
        }
        XCTAssertNil(text.chosenRange)
    }

    /// A paragraph does not scroll by itself. There the same keys scroll the page it stands on.
    func testThePageKeysScrollThePageOfAParagraph() async throws {
        let words = "Let us start with queue books today."
        let page = ScrollView {
            CorrectableTranscriptText(text: words, identity: "paragraph", status: .constant(nil)) { _, _ in nil }
            Color.clear.frame(height: 2000)
        }
        let host = PichiMeetingUIHost(page, size: NSSize(width: 500, height: 300))
        defer { host.close() }
        await host.settle(timeout: 2) { host.transcript(showing: words) != nil }
        let text = try XCTUnwrap(host.transcript(showing: words), host.dump()), scroll = try XCTUnwrap(text.enclosingScrollView)
        XCTAssertTrue(host.window.makeFirstResponder(text))
        host.press(121, "\u{F72D}", modifiers: .function)
        await host.settle(timeout: 3) { scroll.documentVisibleRect.minY > 100 }
        XCTAssertGreaterThan(scroll.documentVisibleRect.minY, 100, "Page down")
        host.press(116, "\u{F72C}", modifiers: .function)
        await host.settle(timeout: 3) { scroll.documentVisibleRect.minY < 1 }
        XCTAssertLessThan(scroll.documentVisibleRect.minY, 1, "Page up")

        // The reader has left the paragraph far behind. Its own ends are of no interest then.
        let last = (scroll.documentView?.frame.height ?? 0) - scroll.documentVisibleRect.height
        for (key, code, characters, flags, isEnd) in [
            ("End", 119, "\u{F72B}", .function, true), ("Home", 115, "\u{F729}", .function, false),
            ("Command with down", 125, "\u{F701}", [.function, .numericPad, .command], true),
            ("Command with up", 126, "\u{F700}", [.function, .numericPad, .command], false),
        ] as [(String, UInt16, String, NSEvent.ModifierFlags, Bool)] {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: 900))
            scroll.reflectScrolledClipView(scroll.contentView)
            host.press(code, characters, modifiers: flags)
            await host.settle(timeout: 3) { abs(scroll.documentVisibleRect.minY - (isEnd ? last : 0)) < 1 }
            XCTAssertEqual(scroll.documentVisibleRect.minY, isEnd ? last : 0, accuracy: 1, key)
        }
        // These two are for the ends of a line, so the page stays.
        for (code, characters) in [(123, "\u{F702}"), (124, "\u{F703}")] as [(UInt16, String)] {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: 900))
            scroll.reflectScrolledClipView(scroll.contentView)
            host.press(code, characters, modifiers: [.function, .numericPad, .command])
            await host.settle(timeout: 0.3) { scroll.documentVisibleRect.minY != 900 }
            XCTAssertEqual(scroll.documentVisibleRect.minY, 900, "Command with left or right")
        }
        XCTAssertNil(text.chosenRange)
    }

    /// Rows that were not in view yet are only guessed, so the end of such a page moves away while it is approached.
    func testHomeAndEndReachTheEndsOfAPageThatBuildsItsRowsOneByOne() async throws {
        // Rows of all heights, and pages whose first rows give a wrong idea of the last ones.
        for sentences in [{ [1, 3, 1, 2, 6, 1, 4, 2, 1, 5][($0 * 7 + $0 / 10) % 10] }, { $0 < 12 ? 1 : 7 }, { $0 > 190 ? 30 : 2 }] as [(Int) -> Int] {
            func words(_ row: Int) -> String {
                (0..<sentences(row)).map { "Sentence \($0) of row \(row) is about queue books." }.joined(separator: " ")
            }
            let host = PichiMeetingUIHost(ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    ForEach(0..<200, id: \.self) { row in
                        CorrectableTranscriptText(text: words(row), identity: "\(row)", status: .constant(nil)) { _, _ in nil }
                    }
                }
                .padding(16)
            }.pageKeysReachItsEnds(lastRow: 199), size: NSSize(width: 500, height: 400))
            defer { host.close() }
            for round in 1...2 {
                for isEnd in [true, false] {
                    let near = words(isEnd ? 0 : 199), far = words(isEnd ? 199 : 0)
                    await host.settle(timeout: 2) { host.transcript(showing: near) != nil }
                    let text = try XCTUnwrap(host.transcript(showing: near), host.dump()), scroll = try XCTUnwrap(text.enclosingScrollView)
                    func isThere() -> Bool {
                        guard let page = scroll.documentView, let last = host.transcript(showing: far) else { return false }
                        let sight = scroll.documentVisibleRect
                        return abs(isEnd ? page.frame.height - sight.maxY : sight.minY) < 1 && last.convert(last.bounds, to: page).intersects(sight)
                    }
                    XCTAssertTrue(host.window.makeFirstResponder(text))
                    host.press(isEnd ? 119 : 115, isEnd ? "\u{F72B}" : "\u{F729}", modifiers: .function)
                    await host.settle(timeout: 2, until: isThere)
                    await host.settle(timeout: 0.4)
                    XCTAssertTrue(isThere(), "\(isEnd ? "End" : "Home") \(round): \(scroll.documentVisibleRect) of \(scroll.documentView?.frame.height ?? 0)")
                }
            }
        }
    }

    /// The way to one end stops when the reader turns round.
    func testHomeRightAfterEndStaysAtTheBeginning() async throws {
        let words = (0..<60).map { "Sentence \($0) is about queue books." }.joined(separator: " ")
        let host = PichiMeetingUIHost(ScrollView {
            LazyVStack { CorrectableTranscriptText(text: words, identity: "paragraph", status: .constant(nil)) { _, _ in nil }.id(0) }
        }.pageKeysReachItsEnds(lastRow: 0), size: NSSize(width: 500, height: 200))
        defer { host.close() }
        await host.settle(timeout: 2) { host.transcript(showing: words) != nil }
        let text = try XCTUnwrap(host.transcript(showing: words), host.dump()), scroll = try XCTUnwrap(text.enclosingScrollView)
        XCTAssertTrue(host.window.makeFirstResponder(text))
        host.press(119, "\u{F72B}", modifiers: .function)
        await host.settle(timeout: 1) { scroll.documentVisibleRect.minY > 100 }
        XCTAssertGreaterThan(scroll.documentVisibleRect.minY, 100, "End")
        host.press(115, "\u{F729}", modifiers: .function)
        await host.settle(timeout: 0.5)
        XCTAssertLessThan(scroll.documentVisibleRect.minY, 1, "Home")
    }

    /// The words wrap at the width the page gives them, and the page leaves them the height they need.
    func testALongParagraphFollowsTheWidthOfThePage() async throws {
        let model = Model()
        model.text = String(repeating: "Let us start with queue books today. ", count: 12)
        let (host, text) = try await self.open(model)
        for width in [660.0, 300, 480] {
            model.width = width
            await host.settle(timeout: 2) { abs(text.frame.width - width) < 1 }
            let manager = try XCTUnwrap(text.layoutManager), container = try XCTUnwrap(text.textContainer)
            manager.ensureLayout(for: container)
            let used = manager.usedRect(for: container)
            XCTAssertLessThanOrEqual(used.maxX, width + 1, "The words wrap")
            XCTAssertGreaterThan(used.height, 40)
            XCTAssertEqual(text.frame.height, ceil(used.height), accuracy: 1)
        }
    }

    /// The field is taller than a line of text. It reaches into the space around its line and pushes no other one,
    /// and what is typed stands on the baseline of the words beside it.
    func testTheFieldMovesNoLine() async throws {
        let long = String(repeating: "Let us start with queue books today. ", count: 8)
        for (source, word) in [("Agreed", "Agreed"), ("Let us start today.", "start"), (long + "All of us agreed.", "agreed")] {
            let model = Model()
            model.text = source
            let (host, text) = try await self.open(model)
            let manager = try XCTUnwrap(text.layoutManager)
            /// The top of the last line, and the baseline its first letter stands on.
            func line() -> (top: CGFloat, baseline: CGFloat) {
                var glyphs = NSRange()
                let last = manager.glyphIndexForCharacter(at: (text.string as NSString).length - 1)
                let top = manager.lineFragmentRect(forGlyphAt: last, effectiveRange: &glyphs).minY
                return (top, top + manager.location(forGlyphAt: glyphs.location).y)
            }
            let height = text.frame.height, before = line()
            let field = try await host.openCorrection(of: word, in: text)
            await host.settle(timeout: 0.3)
            let holder = try XCTUnwrap(field.superview)
            XCTAssertEqual(text.frame.height, height, accuracy: 0.5, source)
            XCTAssertEqual(line().top, before.top, accuracy: 0.5, source)
            // A word that is a whole line has no letters beside it to keep the baseline to the point.
            XCTAssertEqual(holder.frame.minY + field.firstBaselineOffsetFromTop, before.baseline, accuracy: word == source ? 1.1 : 0.5, source)
            XCTAssertFalse(text.clipsToBounds, "The whole field is seen, also above the first line")
        }
    }

    /// What stands behind the check mark and the cross belongs to this window, whatever the appearance of the whole app.
    func testTheFieldTakesTheAppearanceOfItsOwnWindow() async throws {
        // The system's own colors look different in each appearance.
        var words = DictionarySelectableTranscript(text: NSAttributedString(string: "Let us start today."), onCorrect: nil)
        words.inlineEditingEnabled = true
        words.onEdit = { _, _ in true }
        let host = PichiMeetingUIHost(words, size: NSSize(width: 400, height: 200))
        defer { host.close() }
        await host.settle(timeout: 3) { host.transcript(showing: "Let us start today.") != nil }
        let text = try XCTUnwrap(host.transcript(showing: "Let us start today."), host.dump())
        _ = try await host.openCorrection(of: "start", in: text)
        for (appearance, light) in [(NSAppearance.Name.aqua, true), (.darkAqua, false), (.aqua, true)] {
            text.window?.appearance = NSAppearance(named: appearance)
            await host.settle(timeout: 1) { (try? self.isFieldLight(in: host)) == light }
            XCTAssertEqual(try self.isFieldLight(in: host), light, appearance.rawValue)
        }
    }

    /// A theme has colors of its own. The page can change it while the field is open.
    func testAnOpenFieldTakesTheNewTheme() async throws {
        let model = Model(), (host, text) = try await self.open(model)
        text.window?.appearance = NSAppearance(named: .aqua)
        let field = try await host.openCorrection(of: "start", in: text)
        try host.type("begin", into: field)
        for (theme, light) in [(AppTheme.light, true), (.dark, false), (.light, true)] {
            model.theme = theme
            await host.settle(timeout: 1) { (try? self.isFieldLight(in: host)) == light }
            XCTAssertEqual(try self.isFieldLight(in: host), light)
        }
        XCTAssertEqual(host.correctionField?.stringValue, "begin")
    }

    private func isFieldLight(in host: PichiMeetingUIHost) throws -> Bool {
        let fill = try XCTUnwrap(host.correctionField?.superview?.layer?.backgroundColor, host.dump())
        return try XCTUnwrap(NSColor(cgColor: fill)?.usingColorSpace(.deviceRGB)).brightnessComponent > 0.5
    }

    func testEscapeAndTheCrossKeepTheText() async throws {
        let model = Model(), (host, text) = try await self.open(model)
        for closes in [{ host.press(53, "\u{1b}") }, { self.buttons(of: text, in: host).last.map { _ = host.click(host.center(of: $0)) } }] as [() -> Void] {
            let field = try await host.openCorrection(of: "start", in: text)
            try host.type("draft", into: field)
            closes()
            await host.settle(timeout: 2) { host.correctionField == nil }
            XCTAssertNil(host.correctionField)
            XCTAssertEqual(text.string, model.text)
        }
        XCTAssertEqual(model.saved, [])
        XCTAssertEqual(model.ends, 2)
    }

    func testTheSameWordsAreNoCorrection() async throws {
        let model = Model(), (host, text) = try await self.open(model)
        for typed in ["queue books", " queue   books\n"] {
            host.drag(from: try host.point(of: "queue", in: text), to: try host.point(of: "books", in: text))
            await host.settle(timeout: 2) { host.correctionField != nil }
            try host.type(typed, into: try XCTUnwrap(host.correctionField))
            host.pressReturn()
            await host.settle(timeout: 1) { host.correctionField == nil }
            XCTAssertNil(host.correctionField, "Spaces are the text's own")
            XCTAssertEqual(text.string, model.text)
        }
        XCTAssertEqual(model.saved, [])
        XCTAssertEqual(model.ends, 2)
    }

    func testAClickElsewhereClosesOnlyAnUntouchedField() async throws {
        let model = Model(), (host, text) = try await self.open(model)
        _ = try await host.openCorrection(of: "start", in: text)
        host.click(NSPoint(x: 300, y: 40), throughApplication: true)
        await host.settle(timeout: 1) { host.correctionField == nil }
        XCTAssertNil(host.correctionField, "Nothing was typed, so nothing is lost")

        let field = try await host.openCorrection(of: "start", in: text)
        try host.type("draft", into: field)
        host.click(NSPoint(x: 300, y: 40), throughApplication: true)
        await host.settle(timeout: 0.5)
        XCTAssertEqual(host.correctionField?.stringValue, "draft")

        // The same goes for another word of this text. It opens no field of its own.
        host.click(try host.point(of: "books", in: text), throughApplication: true)
        await host.settle(timeout: 0.5)
        XCTAssertEqual(host.correctionField?.stringValue, "draft")
        host.press(53, "\u{1b}")
        await host.settle(timeout: 1) { host.correctionField == nil }
        _ = try await host.openCorrection(of: "start", in: text)
        host.click(try host.point(of: "books", in: text), throughApplication: true)
        await host.settle(timeout: 0.5)
        XCTAssertNil(host.correctionField)
        XCTAssertNil(text.chosenRange)
        XCTAssertEqual(model.saved, [])
    }

    /// Copying needs no field, and a piece that no field can hold is still copied: a long one, or one of several lines.
    func testAPieceThatFitsNoFieldStaysChosenAndIsCopied() async throws {
        for piece in [Array(repeating: "слово и ещё одно слово", count: 20).joined(separator: ", "), "слово\nи ещё"] {
            let model = Model()
            model.text = "begin " + piece + " finish."
            let (host, text) = try await self.open(model)
            func isOffered(_ action: Selector) -> Bool {
                text.validateUserInterfaceItem(NSMenuItem(title: "", action: action, keyEquivalent: ""))
            }
            XCTAssertFalse(isOffered(#selector(NSText.copy(_:))), "Nothing is chosen yet")
            XCTAssertTrue(isOffered(#selector(NSResponder.selectAll(_:))))
            host.drag(from: try host.point(of: "begin", in: text), to: try host.point(of: "finish", in: text))
            await host.settle(timeout: 0.5)
            XCTAssertNil(host.correctionField)
            let chosen = String(text.string.dropLast())
            XCTAssertEqual(text.chosenRange.map { (text.string as NSString).substring(with: $0) }, chosen)
            XCTAssertTrue(isOffered(#selector(NSText.copy(_:))))
            text.copy(nil)
            XCTAssertEqual(text.pasteboard.string(forType: .string), chosen)

            _ = try await host.openCorrection(of: "begin", in: text)
            XCTAssertFalse(isOffered(#selector(NSResponder.selectAll(_:))), "The field has its own")
        }
    }

    /// The other ways to choose a piece, as in any other text: a second click with Shift, and three clicks for a paragraph.
    func testShiftAndThreeClicksChooseWhatIsCopied() async throws {
        let model = Model()
        model.text = "Let us start with queue books today.\nPlease ask Vera first.\nAgreed."
        model.hasSound = true
        let (host, text) = try await self.open(model)
        func chosen() -> String? { text.chosenRange.map { (text.string as NSString).substring(with: $0) } }
        host.click(try host.point(of: "queue", in: text), throughApplication: true)
        XCTAssertEqual(chosen(), "queue")
        for (word, piece) in [("ask", "queue books today.\nPlease ask"), ("start", "start with queue")] {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] { try self.send(type, at: host.point(of: word, in: text), modifiers: .shift, to: host) }
            await host.settle(timeout: 0.2)
            XCTAssertEqual(chosen(), piece)
        }
        XCTAssertEqual(model.played, ["queue"], "Only the first click listens")

        let place = try host.point(of: "Vera", in: text)
        for count in 1...3 {
            host.click(place, count: count, throughApplication: true)
            await host.settle(timeout: 0.1)
            XCTAssertEqual(host.correctionField != nil, count == 2)
        }
        XCTAssertEqual(chosen(), "Please ask Vera first.")
        XCTAssertFalse(model.isPlaying)
        text.copy(nil)
        XCTAssertEqual(text.pasteboard.string(forType: .string), "Please ask Vera first.")
    }

    /// Near the end of a line the field has no room and opens in the next one, not under the pointer. Beside the words
    /// there is nothing to open at all.
    func testThreeClicksTakeTheParagraphWhereverTheyAre() async throws {
        let model = Model()
        model.width = 300
        model.text = "Agreed.\nPlease ask Vera first whether the numbers of the last quarter are ready, and tell us.\nLet us start."
        let (host, text) = try await self.open(model), source = text.string as NSString
        let paragraph = source.paragraphRange(for: source.range(of: "Vera"))
        let words = DictionaryInlineTextEdit.wordRanges(in: text.string).filter { NSIntersectionRange($0, paragraph).length > 0 }
        var places = try words.map { try (source.substring(with: $0), host.point(of: source.substring(with: $0), in: text)) }
        places.append(("a space", try host.point(of: " ask", in: text, at: 0.02)))
        places.append(("the full stop", try host.point(of: "tell us.", in: text, at: 0.99)))
        places.append(("the end of a line", NSPoint(x: host.frameInWindow(text).maxX - 3, y: try host.point(of: "tell us.", in: text).y)))
        var movedFields = 0
        for (name, place) in places {
            for count in 1...3 {
                host.click(place, count: count, throughApplication: true)
                await host.settle(timeout: 0.05)
                if count == 2, let field = host.correctionField, !host.frameInWindow(field).contains(place) { movedFields += 1 }
            }
            XCTAssertNil(host.correctionField, name)
            XCTAssertEqual(text.chosenRange.map(source.substring(with:)), source.substring(with: paragraph).trimmingCharacters(in: .newlines), name)
            host.press(53, "\u{1b}")
        }
        XCTAssertGreaterThan(movedFields, 0, "Some of the fields did not fit under the pointer")
    }

    /// The player that the first click opens takes the lower part of the page, and the lowest lines move up for it.
    func testTheThirdClickTakesTheParagraphOfTheFirstWhenTheTextMoves() async throws {
        let source = (1...80).map { "Line \($0) is about queue books." }.joined(separator: "\n")
        for (isEnabled, startsInField) in [(true, false), (true, true), (false, false)] {
            let model = Model()
            (model.text, model.documentID, model.hasSound, model.isEnabled) = (source, UUID(), true, isEnabled)
            let (host, text) = try await self.open(model), scroll = try XCTUnwrap(text.enclosingScrollView)
            let place = try host.point(of: "Line 4 ", in: text), name = "corrected: \(isEnabled), a field was open: \(startsInField)"
            if startsInField {
                // The first click of the next series only closes this one.
                _ = try await host.openCorrection(of: "9", in: text)
            }
            for count in 1...3 {
                host.click(place, count: count, throughApplication: true)
                await host.settle(timeout: 0.05)
                guard count == 1 else { continue }
                scroll.contentView.scroll(to: NSPoint(x: 0, y: scroll.documentVisibleRect.minY + 60))
                scroll.reflectScrolledClipView(scroll.contentView)
            }
            let taken = text.chosenRange ?? text.selectedRange()
            XCTAssertEqual((text.string as NSString).substring(with: taken), "Line 4 is about queue books.", name)
            XCTAssertNil(host.correctionField, name)
            host.close()
        }
    }

    /// Whatever was taken at once, the arrows and Shift go on from its words.
    func testArrowsAndShiftGoOnFromAPiece() async throws {
        let model = Model()
        model.text = "Let us start with queue books today.\nPlease ask Vera first.\nAgreed."
        let (host, text) = try await self.open(model)
        func chosen() -> String? { text.chosenRange.map { (text.string as NSString).substring(with: $0) } }
        func arrow(_ code: UInt16, _ characters: String, _ flags: NSEvent.ModifierFlags = []) { host.press(code, characters, modifiers: flags.union([.function, .numericPad])) }
        func takeParagraph() async throws {
            let place = try host.point(of: "Vera", in: text)
            for count in 1...3 { host.click(place, count: count, throughApplication: true); await host.settle(timeout: 0.05) }
            XCTAssertEqual(chosen(), "Please ask Vera first.")
        }
        for (code, characters, flags, expected) in [
            (124, "\u{F703}", [], "Agreed"), (123, "\u{F702}", [], "today"), (125, "\u{F701}", [], "Agreed"),
            (124, "\u{F703}", .shift, "Please ask Vera first.\nAgreed"), (123, "\u{F702}", .shift, "Please ask Vera"),
        ] as [(UInt16, String, NSEvent.ModifierFlags, String)] {
            try await takeParagraph()
            arrow(code, characters, flags)
            XCTAssertEqual(chosen(), expected, "\(code) \(flags)")
        }
        text.selectAll(nil)
        arrow(123, "\u{F702}")
        XCTAssertEqual(chosen(), "Let")
        text.selectAll(nil)
        arrow(124, "\u{F703}")
        XCTAssertEqual(chosen(), "Agreed")

        // A piece of two paragraphs fits no field. Shift moves the end of the drag, wherever the drag began.
        for (from, to, click, expected) in [("start", "Agreed", "ask", "start with queue books today.\nPlease ask"),
                                            ("Agreed", "start", "ask", "ask Vera first.\nAgreed")] {
            host.drag(from: try host.point(of: from, in: text), to: try host.point(of: to, in: text))
            await host.settle(timeout: 0.2)
            XCTAssertEqual(chosen(), "start with queue books today.\nPlease ask Vera first.\nAgreed")
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] { try self.send(type, at: host.point(of: click, in: text), modifiers: .shift, to: host) }
            XCTAssertEqual(chosen(), expected)
        }
    }

    /// Beyond the edge a drag scrolls a long transcript, also while the pointer rests there and tells nothing more.
    func testADragThatRestsBeyondTheEdgeScrollsOn() async throws {
        let model = Model()
        model.documentID = UUID()
        model.text = (1...300).map { "Line \($0) is about queue books." }.joined(separator: "\n")
        let (host, text) = try await self.open(model)
        let page = try XCTUnwrap(text.enclosingScrollView), sight = host.frameInWindow(page)
        let below = NSPoint(x: sight.midX, y: sight.minY - 15)
        try self.send(.leftMouseDown, at: host.point(of: "Line 2 ", in: text), to: host)
        try self.send(.leftMouseDragged, at: below, to: host)
        let distance = 3 * sight.height
        await host.settle(timeout: 10) { page.documentVisibleRect.minY > distance }
        XCTAssertGreaterThan(page.documentVisibleRect.minY, distance)
        try self.send(.leftMouseUp, at: below, to: host)
        let place = page.documentVisibleRect.minY, chosen = try XCTUnwrap(text.chosenRange)
        XCTAssertEqual(chosen.location, (text.string as NSString).range(of: "Line 2 ").location)
        XCTAssertGreaterThan(chosen.length, 1000)
        await host.settle(timeout: 0.3)
        XCTAssertEqual(page.documentVisibleRect.minY, place, "The button is up")
        XCTAssertNil(host.correctionField)
    }

    /// Beyond the end of a paragraph a drag has nothing to take, and a page that went on would carry the words away.
    func testADragScrollsThePageOnlyToTheEndOfTheParagraph() async throws {
        let words = (1...12).map { "Line \($0) is about queue books today." }.joined(separator: " ")
        let page = ScrollView {
            Color.clear.frame(height: 220)
            CorrectableTranscriptText(text: words, identity: "paragraph", status: .constant(nil)) { _, _ in nil }
            Color.clear.frame(height: 2000)
        }
        let host = PichiMeetingUIHost(page, size: NSSize(width: 500, height: 300))
        defer { host.close() }
        await host.settle(timeout: 2) { host.transcript(showing: words) != nil }
        let text = try XCTUnwrap(host.transcript(showing: words), host.dump()), scroll = try XCTUnwrap(text.enclosingScrollView)
        let sight = host.frameInWindow(scroll), below = NSPoint(x: sight.midX, y: sight.minY - 15)
        XCTAssertLessThan(host.frameInWindow(text).minY, sight.minY - 20, "It goes on below the edge")
        for _ in 1...2 {
            try self.send(.leftMouseDown, at: host.point(of: "Line 1 ", in: text), to: host)
            try self.send(.leftMouseDragged, at: below, to: host)
            await host.settle(timeout: 5) { host.frameInWindow(text).minY >= sight.minY }
            await host.settle(timeout: 0.5)
            XCTAssertGreaterThanOrEqual(host.frameInWindow(text).minY, sight.minY, "Its end is in view")
            XCTAssertLessThan(host.frameInWindow(text).minY, sight.minY + 40, "The page goes no further")
            try self.send(.leftMouseUp, at: below, to: host)
            let chosen = try XCTUnwrap(text.chosenRange)
            XCTAssertEqual(chosen.location, 0)
            XCTAssertGreaterThan(chosen.length, 320)
        }
    }

    /// The names of the speakers stay at the upper edge of a meeting, over the paragraph that scrolls under them.
    func testNoLineStaysUnderTheHeaderOfThePage() async throws {
        let words = (1...30).map { "Line \($0) is about queue books today." }.joined(separator: " "), headerHeight: CGFloat = 84
        let page = ScrollView {
            LazyVStack(alignment: .leading, spacing: 24, pinnedViews: [.sectionHeaders]) {
                Section {
                    VStack(alignment: .leading, spacing: 24) {
                        CorrectableTranscriptText(text: "Agreed.", identity: "first", status: .constant(nil)) { _, _ in nil }
                        Color.clear.frame(height: 150)
                        CorrectableTranscriptText(text: words, identity: "paragraph", status: .constant(nil)) { _, _ in nil }
                        Color.clear.frame(height: 2000)
                    }
                } header: { Text(verbatim: "Speakers").frame(maxWidth: .infinity, minHeight: headerHeight).background(Color.white) }
            }
        }
        let host = PichiMeetingUIHost(page, size: NSSize(width: 500, height: 400))
        defer { host.close() }
        await host.settle(timeout: 2) { host.transcript(showing: words) != nil }
        let text = try XCTUnwrap(host.transcript(showing: words), host.dump()), scroll = try XCTUnwrap(text.enclosingScrollView)
        let sight = host.frameInWindow(scroll), above = NSPoint(x: sight.midX, y: sight.maxY + 15)
        func showEnd() async {
            let end = text.convert(text.bounds, to: scroll.documentView).maxY
            scroll.contentView.scroll(to: NSPoint(x: 0, y: end - 150))
            scroll.reflectScrolledClipView(scroll.contentView)
            await host.settle(timeout: 0.3)
        }
        await showEnd()
        XCTAssertGreaterThan(host.frameInWindow(text).maxY, sight.maxY, "It begins above the edge")
        try self.send(.leftMouseDown, at: host.point(of: "Line 30 ", in: text), to: host)
        try self.send(.leftMouseDragged, at: above, to: host)
        await host.settle(timeout: 5) { host.frameInWindow(text).maxY <= sight.maxY - headerHeight }
        await host.settle(timeout: 0.3)
        XCTAssertLessThanOrEqual(host.frameInWindow(text).maxY, sight.maxY - headerHeight, "Its first line is below the header")
        XCTAssertGreaterThan(host.frameInWindow(text).maxY, sight.maxY - headerHeight - 60, "The page goes no further")
        try self.send(.leftMouseUp, at: above, to: host)
        XCTAssertEqual(text.chosenRange?.location, 0)

        // The keyboard walks up to the same line.
        await showEnd()
        host.click(try host.point(of: "Line 30 ", in: text), throughApplication: true)
        for _ in 0..<40 where text.chosenRange?.location != 0 {
            host.press(126, "\u{F700}", modifiers: [.function, .numericPad])
            let chosen = try XCTUnwrap(text.chosenRange), manager = try XCTUnwrap(text.layoutManager), container = try XCTUnwrap(text.textContainer)
            let box = manager.boundingRect(forGlyphRange: manager.glyphRange(forCharacterRange: chosen, actualCharacterRange: nil), in: container)
            XCTAssertLessThanOrEqual(text.convert(box, to: nil).maxY, sight.maxY - headerHeight, "The chosen word can be seen")
            if chosen.location < 40 { break }
        }
        XCTAssertLessThan(try XCTUnwrap(text.chosenRange).location, 40)
    }

    /// Around a paragraph the pointer belongs to the page. AppKit does not cut the area of a cursor to the view that asks for it.
    func testTheHandPointsOnlyAtTheTextAndItsButtons() async throws {
        let words = "Let us start with queue books today."
        let page = ScrollView {
            Color.clear.frame(height: 100)
            CorrectableTranscriptText(text: words, identity: "paragraph", status: .constant(nil)) { _, _ in nil }
            Color.clear.frame(height: 2000)
        }
        let host = PichiMeetingUIHost(page, size: NSSize(width: 500, height: 300))
        defer { host.close() }
        await host.settle(timeout: 2) { host.transcript(showing: words) != nil }
        let text = try XCTUnwrap(host.transcript(showing: words), host.dump())
        XCTAssertEqual(try self.hands(of: text), [text.bounds])
        _ = try await host.openCorrection(of: "queue", in: text)
        let buttons = self.buttons(of: text, in: host)
        XCTAssertEqual(buttons.count, 2)
        for button in buttons { XCTAssertEqual(try self.hands(of: button), [button.bounds]) }
        text.enclosingScrollView?.contentView.scroll(to: NSPoint(x: 0, y: 900))
        for view in [text] + buttons { XCTAssertEqual(try self.hands(of: view), [], "Out of sight") }
    }

    /// Where a view asks its window for the pointing hand.
    private func hands(of view: NSView) throws -> [NSRect] {
        let method = try XCTUnwrap(class_getInstanceMethod(NSView.self, #selector(NSView.addCursorRect(_:cursor:))))
        var areas: [NSRect] = []
        let record: @convention(block) (NSView, NSRect, NSCursor) -> Void = { asking, area, cursor in
            if asking === view, cursor === NSCursor.pointingHand { areas.append(area) }
        }
        let usual = method_setImplementation(method, imp_implementationWithBlock(record))
        defer { method_setImplementation(method, usual) }
        view.resetCursorRects()
        return areas
    }

    /// A long transcript keeps its layout and the reader's place, because only the changed part of it is replaced.
    func testOnlyTheDifferingPartOfATextIsReplaced() throws {
        func change(_ old: NSAttributedString, _ new: NSAttributedString) -> [String]? {
            DictionarySelectableTextView.change(from: old, to: new).map {
                [(old.string as NSString).substring(with: $0.old), (new.string as NSString).substring(with: $0.new)]
            }
        }
        func plain(_ text: String) -> NSAttributedString { NSAttributedString(string: text) }
        XCTAssertEqual(change(plain("one two three"), plain("one 2 three")), ["two", "2"])
        XCTAssertEqual(change(plain("one two"), plain("one two")), ["", ""])
        XCTAssertEqual(change(plain("aa"), plain("aaa")), ["", "a"])
        XCTAssertEqual(change(plain(""), plain("new")), ["", "new"])
        XCTAssertEqual(change(plain("so 👍🏽 good"), plain("so 👍🏿 good")), ["👍🏽", "👍🏿"], "An emoji is never cut")
        XCTAssertEqual(change(plain("cafe"), plain("cafe\u{301}")), ["e", "e\u{301}"], "Nor is a letter with its accent")
        let red = NSAttributedString(string: "one two", attributes: [.foregroundColor: NSColor.red])
        XCTAssertNil(change(plain("one two"), red), "Another color needs the whole text")
    }

    /// A new text is laid out once, for its measure and for the screen. Measuring it for another width leaves it alone.
    func testATextIsMeasuredInPlaceOnlyForItsOwnWidth() {
        let text = NSAttributedString(string: Array(repeating: "Let us start with queue books today.", count: 12).joined(separator: " "),
                                      attributes: [.font: NSFont.systemFont(ofSize: 14)])
        let views = (0..<2).map { _ in DictionarySelectableTextView(frame: .zero) }
        for view in views {
            view.textContainer?.lineFragmentPadding = 0
            view.updateDisplayedText(text)
        }
        let wide = views[0].measuredHeight(for: 500), narrow = views[0].measuredHeight(for: 300)
        XCTAssertEqual(views[0].frame.width, 500, "The first width is taken, the next one is measured apart")
        XCTAssertGreaterThan(narrow, wide)
        XCTAssertEqual(views[1].measuredHeight(for: 300), narrow, "Both ways agree")
        XCTAssertEqual(views[1].measuredHeight(for: 500), wide)
    }

    // MARK: - Owner

    func testARefusedCorrectionKeepsTheDraftAndSaysWhy() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let model = Model(), (host, text) = try await self.open(model)
        model.refusal = "This paragraph changed."
        let field = try await host.openCorrection(of: "today", in: text)
        try host.type("tomorrow", into: field)
        host.pressReturn()
        func isExplained() -> Bool { AccessibilityTree.texts(under: host.view).contains("This paragraph changed.") }
        await host.settle(timeout: 2, until: isExplained)
        XCTAssertTrue(isExplained(), host.dump())
        XCTAssertEqual(host.correctionField?.stringValue, "tomorrow")
        XCTAssertFalse(field.isHiddenOrHasHiddenAncestor)
        XCTAssertNotNil(field.currentEditor(), "The draft can be typed on")
        XCTAssertEqual(model.ends, 0)
        XCTAssertNil(model.status, "Refused words are not offered to the dictionary")
        XCTAssertEqual(model.lost, [], "The words wait in the field")

        model.refusal = nil
        host.pressReturn()
        await host.settle(timeout: 2) { host.correctionField == nil }
        XCTAssertEqual(model.saved, ["today > tomorrow"], "The same draft is stored on the next attempt")
        await host.settle(timeout: 2) { !isExplained() }
        XCTAssertFalse(isExplained())
    }

    /// The reader goes on while a correction is stored. When it is refused, its field comes back into sight.
    func testARefusedDraftIsShownToAReaderWhoHasScrolledOn() async throws {
        let model = Model()
        model.documentID = UUID()
        model.text = (1...300).map { "Line \($0) is about queue books and other things that take more than one line of this page." }.joined(separator: "\n")
        let (host, text) = try await self.open(model)
        try host.type("One", into: try await host.openCorrection(of: "Line", in: text))
        model.isStoring = true
        model.refusal = "This paragraph changed."
        host.pressReturn()
        text.scrollRangeToVisible((text.string as NSString).range(of: "Line 200 "))
        await host.settle(timeout: 0.3)
        let field = try XCTUnwrap(text.inlineEditor)
        XCTAssertFalse(text.visibleRect.intersects(field.convert(field.bounds, to: text)))
        model.isStoring = false
        await host.settle(timeout: 2) { text.visibleRect.contains(field.convert(field.bounds, to: text)) }
        XCTAssertTrue(text.visibleRect.contains(field.convert(field.bounds, to: text)))
        XCTAssertEqual(field.stringValue, "One")
    }

    /// Another window or a late transcription can change the text under an open field.
    func testTextThatChangesUnderAnOpenFieldKeepsTheDraft() async throws {
        let model = Model(), (host, text) = try await self.open(model)
        let field = try await host.openCorrection(of: "today", in: text)
        try host.type("tomorrow", into: field)
        model.text = "Let us begin with queue books today."
        await host.settle(timeout: 0.5)
        XCTAssertEqual(host.correctionField?.stringValue, "tomorrow")
        host.press(53, "\u{1b}")
        await host.settle(timeout: 1) { host.correctionField == nil }
        XCTAssertEqual(text.string, "Let us begin with queue books today.", "The new text appears once the field closes")
    }

    func testABusyOwnerDelaysOnlySaving() async throws {
        let model = Model(), (host, text) = try await self.open(model)
        let field = try await host.openCorrection(of: "today", in: text)
        try host.type("tomorrow", into: field)
        model.savingEnabled = false
        await host.settle(timeout: 0.3)
        host.pressReturn()
        await host.settle(timeout: 0.3)
        XCTAssertEqual(host.correctionField?.stringValue, "tomorrow")
        XCTAssertEqual(model.saved, [])
        XCTAssertEqual(self.buttons(of: text, in: host).map(\.isEnabled), [false, true], "Only the check mark waits")

        model.savingEnabled = true
        await host.settle(timeout: 0.3)
        host.pressReturn()
        await host.settle(timeout: 2) { host.correctionField == nil }
        XCTAssertEqual(model.saved, ["today > tomorrow"])
    }

    /// A long meeting takes time to store. The reader sees the typed words at once and never the old ones again.
    func testTypedWordsStandInTheTextWhileTheyAreStored() async throws {
        let model = Model(), (host, text) = try await self.open(model)
        let height = text.frame.height
        let field = try await host.openCorrection(of: "today", in: text)
        try host.type("tomorrow", into: field)
        model.isStoring = true
        host.pressReturn()
        let corrected = "Let us start with queue books tomorrow."
        XCTAssertEqual(text.string, corrected, "The next picture on the screen already has them")
        XCTAssertTrue(field.isHiddenOrHasHiddenAncestor)
        await host.settle(timeout: 0.3)
        XCTAssertEqual(text.frame.height, height, "The line is as tall as before")

        // Nothing here interrupts what is being stored.
        host.pressReturn()
        host.press(53, "\u{1b}")
        XCTAssertFalse(text.beginInlineEdit(range: NSRange(location: 0, length: 3)))
        XCTAssertEqual(text.string, corrected)
        XCTAssertEqual(model.ends, 0)

        var shown: Set<String> = []
        model.isStoring = false
        await host.settle(timeout: 2) { shown.insert(text.string); return host.correctionField == nil }
        XCTAssertEqual(shown, [corrected], "The old word never returns to the screen")
        XCTAssertEqual(text.string, corrected)
        XCTAssertEqual(model.saved, ["today > tomorrow"], "One Return stores one correction")
        XCTAssertEqual(model.ends, 1)
        _ = try await host.openCorrection(of: "start", in: text)
    }

    /// Corrections follow each other faster than a long meeting is written.
    func testTheNextWordsOpenRightAfterTheLastOnesAreStored() async throws {
        let model = Model(), (host, text) = try await self.open(model)
        let first = try await host.openCorrection(of: "today", in: text)
        try host.type("next Friday", into: first)
        model.isStoring = true
        host.pressReturn()
        let shown = "Let us start with queue books next Friday." as NSString
        host.doubleClick(try host.point(of: "Friday", in: text), throughApplication: true)
        await host.settle(timeout: 0.2)
        XCTAssertEqual(text.chosenRange, shown.range(of: "Friday"), "A typed word is pointed at like any other")
        host.drag(from: try host.point(of: "queue", in: text), to: try host.point(of: "books", in: text))
        await host.settle(timeout: 0.2)
        XCTAssertEqual(text.chosenRange, shown.range(of: "queue books"), "The words asked for last wait")
        XCTAssertEqual(model.begins, 1)

        model.isStoring = false
        await host.settle(timeout: 2) { host.correctionField?.stringValue == "queue books" }
        let next = try XCTUnwrap(host.correctionField, host.dump())
        XCTAssertEqual(next.stringValue, "queue books")
        XCTAssertNotNil(next.currentEditor())
        XCTAssertEqual(model.begins, 2)
        try host.type("QuickBooks", into: next)
        host.pressReturn()
        await host.settle(timeout: 2) { model.saved.count == 2 && host.correctionField == nil }
        XCTAssertEqual(model.saved, ["today > next Friday", "queue books > QuickBooks"])
        XCTAssertEqual(text.string, "Let us start with QuickBooks next Friday.")
    }

    /// A meeting shows the corrected text before it is stored. The next word waits for that text only, and the end of the
    /// first save, stored or refused, leaves the field open by then alone.
    func testTheNextWordOpensWhileTheLastOneIsStillStored() async throws {
        for refusal in [nil, "The meeting could not be saved."] {
            let model = Model(), (host, text) = try await self.open(model)
            let source = model.text
            let first = try await host.openCorrection(of: "today", in: text)
            try host.type("tomorrow", into: first)
            model.isStoring = true
            model.refusal = refusal
            host.pressReturn()
            XCTAssertFalse(text.beginInlineEdit(range: NSRange(location: 0, length: 3)), "The page has not taken the new text yet")
            model.text = "Let us start with queue books tomorrow."
            await host.settle(timeout: 0.2)
            host.doubleClick(try host.point(of: "start", in: text), throughApplication: true)
            await host.settle(timeout: 2) { text.inlineEditor?.stringValue == "start" }
            let next = try XCTUnwrap(text.inlineEditor, host.dump())
            XCTAssertEqual(next.stringValue, "start")
            XCTAssertEqual(model.saved, [], "The first correction is still being stored")
            XCTAssertEqual([model.begins, model.ends], [2, 1])

            try host.type("begin", into: next)
            model.isStoring = false
            if refusal != nil { model.text = source }
            await host.settle(timeout: 2) { refusal == nil ? model.saved.count == 1 : !model.lost.isEmpty }
            let expected = refusal.map { [AppLocalization.format("“%@” was not saved. %@", "tomorrow", $0)] } ?? []
            XCTAssertEqual(model.lost, expected, "The reader hears which words are gone and why")
            XCTAssertTrue(text.inlineEditor === next)
            XCTAssertEqual(next.stringValue, "begin")
            guard refusal == nil else { continue }
            host.pressReturn()
            await host.settle(timeout: 2) { model.saved.count == 2 && host.correctionField == nil }
            XCTAssertEqual(model.saved, ["today > tomorrow", "start > begin"])
            XCTAssertEqual(text.string, "Let us begin with queue books tomorrow.")
        }
    }

    /// A page can join a paragraph with its neighbor while a correction is still being stored. The words that came with it
    /// are there at once and can be corrected, but a text without the typed words does not bring the old ones back.
    func testWordsThatJoinTheTextWhileItIsStoredAreShownAtOnce() async throws {
        let model = Model(), (host, text) = try await self.open(model)
        try host.type("tomorrow", into: try await host.openCorrection(of: "today", in: text))
        model.isStoring = true
        host.pressReturn()
        model.text = "Let us start with queue books today. Agreed."
        await host.settle(timeout: 0.3)
        XCTAssertEqual(text.string, "Let us start with queue books tomorrow.")
        model.text = "Let us start with queue books tomorrow. Agreed."
        await host.settle(timeout: 2) { text.string == model.text }
        XCTAssertEqual(text.string, "Let us start with queue books tomorrow. Agreed.")
        host.doubleClick(try host.point(of: "Agreed", in: text), throughApplication: true)
        await host.settle(timeout: 2) { text.inlineEditor?.stringValue == "Agreed" }
        XCTAssertEqual(text.inlineEditor?.stringValue, "Agreed")
        XCTAssertEqual(model.saved, [])
        model.isStoring = false
    }

    /// An owner can take a correction back while it is still being stored: it was undone. Its text counts then.
    func testWordsTakenBackWhileTheyAreStoredLeaveTheTextAtOnce() async throws {
        let model = Model(), (host, text) = try await self.open(model)
        let source = model.text
        for refusal in [nil, "The meeting could not be saved."] {
            try host.type("tomorrow", into: try await host.openCorrection(of: "today", in: text))
            model.isStoring = true
            model.refusal = refusal
            host.pressReturn()
            model.text = "Let us start with queue books tomorrow."
            await host.settle(timeout: 0.2)
            XCTAssertEqual(text.string, "Let us start with queue books tomorrow.")
            model.text = source
            await host.settle(timeout: 1) { text.string == source }
            XCTAssertEqual(text.string, source, "Nobody waits for the end of the save to see it")
            guard refusal == nil else { break }
            host.doubleClick(try host.point(of: "queue", in: text), throughApplication: true)
            await host.settle(timeout: 2) { text.inlineEditor?.stringValue == "queue" }
            XCTAssertEqual(text.inlineEditor?.stringValue, "queue", "The next word opens")
            host.press(53, "\u{1b}")
            await host.settle(timeout: 1) { host.correctionField == nil }
        }
        // Refused after all, the words are not lost.
        model.isStoring = false
        await host.settle(timeout: 2) { host.correctionField?.isHiddenOrHasHiddenAncestor == false }
        XCTAssertEqual(host.correctionField?.stringValue, "tomorrow", host.dump())
    }

    /// A recording that begins stops all corrections. What is being stored by then still finds its field when it is refused.
    func testARefusalFindsItsFieldAlthoughNothingMayBeCorrectedMeanwhile() async throws {
        let model = Model(), (host, text) = try await self.open(model)
        try host.type("tomorrow", into: try await host.openCorrection(of: "today", in: text))
        model.isStoring = true
        model.refusal = "The meeting could not be saved."
        host.pressReturn()
        model.isEnabled = false
        await host.settle(timeout: 0.3)
        XCTAssertEqual(text.string, "Let us start with queue books tomorrow.")
        model.isStoring = false
        model.isEnabled = true
        await host.settle(timeout: 2) { host.correctionField?.isHiddenOrHasHiddenAncestor == false }
        XCTAssertEqual(host.correctionField?.stringValue, "tomorrow", host.dump())
        XCTAssertEqual(model.lost, [])
        model.isEnabled = false
        await host.settle(timeout: 1) { host.correctionField == nil }
        XCTAssertNil(host.correctionField, "An open field closes")
    }

    /// The reader can turn the page before a save ends. A refusal finds no field to open again, so the page tells the
    /// words with the reason, and an owner that counts on a field hears that this edit is over.
    func testARefusalAfterTheTextIsGoneEndsTheEdit() async throws {
        let model = Model(), (host, text) = try await self.open(model)
        try host.type("tomorrow", into: try await host.openCorrection(of: "today", in: text))
        model.isStoring = true
        model.refusal = "The meeting could not be saved."
        host.pressReturn()
        model.isShown = false
        await host.settle(timeout: 2) { text.window == nil }
        XCTAssertNil(text.window)
        await host.settle(timeout: 0.2)
        let ends = model.ends
        model.isStoring = false
        await host.settle(timeout: 2) { model.ends > ends }
        XCTAssertEqual(model.ends, ends + 1)
        XCTAssertEqual(model.lost, [AppLocalization.format("“%@” was not saved. %@", "tomorrow", "The meeting could not be saved.")])
    }

    /// Another section of the app takes the page out of the window, where nothing is drawn, and the page is built anew for
    /// the reader who comes back. The refused words are told instead of waiting in a field that nobody has seen.
    func testARefusalWhileThePageIsOutOfTheWindowTellsTheWords() async throws {
        let model = Model(), (host, text) = try await self.open(model)
        try host.type("tomorrow", into: try await host.openCorrection(of: "today", in: text))
        model.isStoring = true
        model.refusal = "The meeting could not be saved."
        host.pressReturn()
        await host.settle(timeout: 0.2)
        host.window.contentView = NSView()
        XCTAssertNil(text.window)
        model.isStoring = false
        for _ in 0..<100 where model.lost.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(model.lost, [AppLocalization.format("“%@” was not saved. %@", "tomorrow", "The meeting could not be saved.")])
        XCTAssertEqual(model.ends, 1)
        host.window.contentView = host.view
        await host.settle(timeout: 0.5)
        XCTAssertNil(host.correctionField, "The words are told once")
        XCTAssertEqual(text.string, model.text)
        let next = try await host.openCorrection(of: "today", in: text)
        XCTAssertEqual(next.stringValue, "today")
    }

    func testARefusedDraftComesBeforeTheWordThatWaits() async throws {
        let model = Model(), (host, text) = try await self.open(model)
        let field = try await host.openCorrection(of: "today", in: text)
        try host.type("tomorrow", into: field)
        model.isStoring = true
        model.refusal = "This paragraph changed."
        host.pressReturn()
        host.doubleClick(try host.point(of: "start", in: text), throughApplication: true)
        await host.settle(timeout: 0.2)
        XCTAssertNotNil(text.chosenRange)
        model.isStoring = false
        await host.settle(timeout: 0.5)
        XCTAssertEqual(host.correctionField?.stringValue, "tomorrow")
        XCTAssertFalse(field.isHiddenOrHasHiddenAncestor)
        XCTAssertNil(text.chosenRange)
    }

    /// Two paragraphs of a page that lets one of them be corrected at a time.
    private struct Pair: View {
        var sound: (String) -> TranscriptSound? = { _ in nil }
        @State private var edited: String?

        var body: some View {
            VStack(alignment: .leading) {
                ForEach(["Hello there.", "Let us start."], id: \.self) { text in
                    CorrectableTranscriptText(
                        text: text, identity: text, sound: self.sound(text), status: .constant(nil),
                        onBegin: {
                            guard self.edited == nil || self.edited == text else { return false }
                            self.edited = text
                            return true
                        },
                        onEnd: { self.edited = nil }
                    ) { _, _ in nil }
                }
            }
            .padding(20)
        }
    }

    /// The word that waits for its turn has the focus, also when the menu asked for it, so whoever goes back to the first
    /// field has forgotten it.
    func testAWordOfAnotherTextWaitsOnlyWhileItHasTheFocus() async throws {
        let host = PichiMeetingUIHost(Pair(), size: NSSize(width: 600, height: 300))
        defer { host.close() }
        await host.settle(timeout: 3) { host.transcript(showing: "Let us start.") != nil }
        let first = try XCTUnwrap(host.transcript(showing: "Hello there.")), second = try XCTUnwrap(host.transcript(showing: "Let us start."))
        let field = try await host.openCorrection(of: "Hello", in: first)
        try host.type("Draft", into: field)
        host.doubleClick(try host.point(of: "start", in: second), throughApplication: true)
        // Its turn is asked for in the next event, when something else can have the focus.
        host.window.makeFirstResponder(field)
        await host.settle(timeout: 0.2)
        XCTAssertEqual(second.chosenRange, (second.string as NSString).range(of: "start"))
        XCTAssertTrue(host.window.firstResponder === second)
        host.window.makeFirstResponder(field)
        XCTAssertNil(second.chosenRange)
        host.press(53, "\u{1b}")
        await host.settle(timeout: 0.3)
        XCTAssertNil(host.correctionField, "Nothing opens by itself")
    }

    /// The corrected text arrives while SwiftUI updates the page, and a page must not change its state then.
    func testThePageHearsOfTheEndOfACorrectionAfterItsOwnUpdate() async throws {
        let model = Model(), (host, text) = try await self.open(model)
        let field = try await host.openCorrection(of: "today", in: text)
        try host.type("tomorrow", into: field)
        text.onSave = { _, _ in nil }
        host.pressReturn()
        await host.settle(timeout: 0.2)
        XCTAssertNotNil(host.correctionField, "It waits for the corrected text")
        text.updateDisplayedText(NSAttributedString(string: "Let us start with queue books tomorrow."))
        XCTAssertNil(host.correctionField)
        XCTAssertEqual(model.ends, 0)
        await host.settle(timeout: 1) { model.ends == 1 }
        XCTAssertEqual(model.ends, 1)
    }

    func testAnotherTextClosesTheFieldAndTellsTheOwner() async throws {
        let model = Model(), (host, text) = try await self.open(model)
        let field = try await host.openCorrection(of: "today", in: text)
        try host.type("tomorrow", into: field)
        model.identity = "second"
        model.text = "Another meeting."
        await host.settle(timeout: 1) { host.correctionField == nil && model.ends == 1 }
        XCTAssertNil(host.correctionField)
        XCTAssertEqual(text.string, "Another meeting.")
        XCTAssertEqual(model.ends, 1)
        XCTAssertEqual(model.saved, [])
    }

    func testATextThatMayNotBeCorrectedIsPlainText() async throws {
        let model = Model()
        model.isEnabled = false
        let (host, text) = try await self.open(model)
        XCTAssertTrue(text.isSelectable)
        XCTAssertFalse(text.isEditable)
        host.doubleClick(try host.point(of: "today", in: text))
        await host.settle(timeout: 0.3)
        XCTAssertNil(host.correctionField)
        XCTAssertNil(text.accessibilityCustomActions())
        XCTAssertNil(text.toolTip)
        model.isEnabled = true
        await host.settle(timeout: 1) { !text.isSelectable }
        _ = try await host.openCorrection(of: "today", in: text)
    }

    // MARK: - Listening

    func testAClickPlaysFromItsWordAtOnce() async throws {
        let model = Model()
        model.hasSound = true
        let (host, text) = try await self.open(model)
        host.click(try host.point(of: "queue", in: text), throughApplication: true)
        XCTAssertEqual(model.played, ["queue"], "Nobody waits whether a second click follows")
        XCTAssertEqual(text.chosenRange, (text.string as NSString).range(of: "queue"), "The word stays marked")
        host.click(try host.point(of: "today", in: text), throughApplication: true)
        XCTAssertEqual(model.played, ["queue", "today"])
        await host.settle(timeout: NSEvent.doubleClickInterval + 0.2)
        XCTAssertNil(host.correctionField)
        XCTAssertEqual(model.begins, 0)

        // The clicked word is chosen, so the keyboard goes on from it.
        host.press(36, "\r")
        await host.settle(timeout: 1) { host.correctionField != nil }
        XCTAssertEqual(host.correctionField?.stringValue, "today")
        XCTAssertFalse(model.isPlaying, "Whoever types does not listen")
        XCTAssertTrue(model.isPlayerOpen, "The sound can go on afterwards")
    }

    func testADoubleClickCorrectsItsWordAndTakesTheSoundBack() async throws {
        let model = Model()
        model.hasSound = true
        let (host, text) = try await self.open(model)
        for wasOpen in [false, true] {
            (model.played, model.isPlayerOpen, model.isPlaying) = ([], wasOpen, false)
            let field = try await host.openCorrection(of: "start", in: text)
            XCTAssertEqual(field.stringValue, "start")
            XCTAssertEqual(model.played, ["start"])
            XCTAssertFalse(model.isPlaying)
            XCTAssertEqual(model.isPlayerOpen, wasOpen, "Only a player that the first click opened goes away")
            host.press(53, "\u{1b}")
            await host.settle(timeout: 1) { host.correctionField == nil }
        }

        // Beside the words there is nothing to take back.
        model.isPlayerOpen = false
        host.click(try host.point(of: "start", in: text), throughApplication: true)
        await host.settle(timeout: NSEvent.doubleClickInterval + 0.1)
        host.doubleClick(NSPoint(x: host.frameInWindow(text).maxX - 5, y: try host.point(of: "start", in: text).y), throughApplication: true)
        await host.settle(timeout: 0.2)
        XCTAssertNil(host.correctionField)
        XCTAssertTrue(model.isPlayerOpen)
        XCTAssertTrue(model.isPlaying)
    }

    /// The player that opens for the first click can cover its word or move it.
    func testTheSecondClickMeansTheWordOfTheFirst() async throws {
        let model = Model()
        model.hasSound = true
        let (host, text) = try await self.open(model)
        let point = try host.point(of: "queue", in: text)
        host.click(point, throughApplication: true)
        model.inset = 60
        await host.settle(timeout: 0.1)
        XCTAssertGreaterThan(abs(try host.point(of: "queue", in: text).y - point.y), 40, "The word is not there any more")
        host.click(point, count: 2, throughApplication: true)
        await host.settle(timeout: 1) { host.correctionField != nil }
        XCTAssertEqual(host.correctionField?.stringValue, "queue")
        XCTAssertFalse(model.isPlayerOpen)
        host.press(53, "\u{1b}")
        await host.settle(timeout: 1) { host.correctionField == nil }

        // A click of its own means what is under it, however fast it follows.
        host.click(try host.point(of: "queue", in: text), throughApplication: true)
        host.click(try host.point(of: "today", in: text), throughApplication: true)
        await host.settle(timeout: 0.3)
        XCTAssertNil(host.correctionField)
        XCTAssertEqual(model.played.suffix(2), ["queue", "today"])
    }

    /// A text that is only read has no field. There the second click selects the word, wherever the player has moved it.
    func testTheSecondClickSelectsTheWordOfATextThatIsOnlyRead() async throws {
        let model = Model()
        (model.hasSound, model.isEnabled) = (true, false)
        let (host, text) = try await self.open(model)
        // This text follows the pointer itself until the release, so the page has to stand still by then.
        await host.settle(timeout: 0.2)
        let point = try host.point(of: "queue", in: text)
        host.click(point, throughApplication: true)
        XCTAssertEqual(model.played, ["queue"])
        XCTAssertTrue(model.isPlayerOpen)
        model.inset = 60
        await host.settle(timeout: 0.1)
        XCTAssertGreaterThan(abs(try host.point(of: "queue", in: text).y - point.y), 40, "The word is not there any more")
        host.click(point, count: 2, throughApplication: true)
        await host.settle(timeout: 0.3)
        XCTAssertEqual(text.selectedRange(), (text.string as NSString).range(of: "queue"))
        XCTAssertFalse(model.isPlayerOpen)
        XCTAssertNil(host.correctionField)
    }

    func testDraggingCorrectsThePhraseAndPausesTheSound() async throws {
        let model = Model()
        model.hasSound = true
        let (host, text) = try await self.open(model)
        (model.isPlayerOpen, model.isPlaying) = (true, true)
        host.drag(from: try host.point(of: "queue", in: text), to: try host.point(of: "books", in: text))
        await host.settle(timeout: 2) { host.correctionField != nil }
        XCTAssertEqual(host.correctionField?.stringValue, "queue books")
        XCTAssertEqual(model.played, [])
        XCTAssertTrue(model.isPlayerOpen)
        XCTAssertFalse(model.isPlaying)
    }

    func testWithoutItsSoundAClickOnlyChoosesTheWord() async throws {
        let model = Model(), (host, text) = try await self.open(model)
        XCTAssertEqual(text.toolTip, AppLocalization.text("Double-click a word or drag across a phrase to correct it."))
        host.click(try host.point(of: "queue", in: text), throughApplication: true)
        host.press(49, " ")
        await host.settle(timeout: 0.3)
        XCTAssertNil(host.correctionField)
        XCTAssertEqual(text.chosenRange, (text.string as NSString).range(of: "queue"))
        XCTAssertEqual(model.played, [])
        XCTAssertEqual(text.accessibilityCustomActions()?.map(\.name), [AppLocalization.text("Edit text")])
        let field = try await host.openCorrection(of: "queue", in: text)
        XCTAssertEqual(field.stringValue, "queue")
    }

    func testATextThatIsOnlyReadPlaysToo() async throws {
        let model = Model()
        (model.hasSound, model.isEnabled) = (true, false)
        let (host, text) = try await self.open(model)
        XCTAssertEqual(text.toolTip, AppLocalization.text("Click a word to listen from it."))
        // For the first click in a window AppKit follows the real pointer, which is elsewhere.
        host.click(try host.point(of: "queue", in: text))
        model.played = []
        text.setSelectedRange(NSRange(location: 0, length: 6))
        host.click(try host.point(of: "queue", in: text))
        XCTAssertEqual(model.played, ["queue"])
        XCTAssertEqual(text.selectedRange().length, 0)
        host.doubleClick(try host.point(of: "today", in: text))
        XCTAssertEqual(text.selectedRange(), (text.string as NSString).range(of: "today"), "A double click selects, as in any text")
        XCTAssertFalse(model.isPlaying)
        XCTAssertNil(host.correctionField)
        XCTAssertEqual(text.accessibilityCustomActions()?.map(\.name), [AppLocalization.text("Listen from this word")])
    }

    /// The microphone would hear an old recording, so its words start nothing while a new one runs.
    func testWhileARecordingRunsAClickOnlyChoosesTheWord() async throws {
        let model = Model()
        (model.hasSound, model.isHeard) = (true, true)
        let (host, text) = try await self.open(model), words = text.string as NSString
        XCTAssertEqual(text.toolTip, self.tip("While a recording is running, a click plays no sound.",
                                              "Double-click a word or drag across a phrase to correct it."))
        XCTAssertEqual(text.accessibilityCustomActions()?.map(\.name), [AppLocalization.text("Edit text")])
        XCTAssertEqual(text.accessibilityHelp(), AppLocalization.text("Choose a word with the arrow keys and press Return to correct it."))
        host.click(try host.point(of: "queue", in: text), throughApplication: true)
        XCTAssertEqual(text.chosenRange, words.range(of: "queue"))
        host.press(49, " ")
        let field = try await host.openCorrection(of: "books", in: text)
        XCTAssertEqual(field.stringValue, "books")
        host.press(53, "\u{1b}")
        await host.settle(timeout: 1) { host.correctionField == nil }
        XCTAssertEqual(model.played, [])
        XCTAssertFalse(model.isPlayerOpen)

        // A button of the page plays all the same. The space bar pauses it, but starts nothing, and a word leads nowhere.
        (model.isPlayerOpen, model.isPlaying) = (true, true)
        host.click(try host.point(of: "today", in: text), throughApplication: true)
        XCTAssertTrue(model.isPlaying)
        host.press(49, " ")
        XCTAssertFalse(model.isPlaying)
        host.press(49, " ")
        XCTAssertFalse(model.isPlaying)
        XCTAssertEqual(model.played, [])

        // The recording is over.
        model.isHeard = false
        try self.enterPointer(text, in: host)
        XCTAssertEqual(text.toolTip, self.tip("Click a word to listen from it.", "Double-click a word or drag across a phrase to correct it."))
        host.press(49, " ")
        XCTAssertEqual(model.played, ["today"])
    }

    func testWhileARecordingRunsATextThatIsOnlyReadIsSilentToo() async throws {
        let model = Model()
        (model.hasSound, model.isEnabled) = (true, false)
        let (host, text) = try await self.open(model)
        // For the first click in a window AppKit follows the real pointer, which is elsewhere.
        host.click(try host.point(of: "queue", in: text))
        (model.played, model.isHeard) = ([], true)
        try self.enterPointer(text, in: host)
        XCTAssertEqual(text.toolTip, AppLocalization.text("While a recording is running, a click plays no sound."))
        (model.isPlayerOpen, model.isPlaying) = (false, false)
        host.click(try host.point(of: "today", in: text))
        host.press(49, " ")
        XCTAssertEqual(model.played, [])
        XCTAssertFalse(model.isPlayerOpen)
        XCTAssertNil(text.accessibilityCustomActions())
    }

    /// The word that plays stays marked, and the one the next click would take is marked as well.
    func testTheWordUnderThePointerIsMarkedBesideTheChosenOne() async throws {
        let model = Model()
        model.hasSound = true
        let (host, text) = try await self.open(model)
        let words = text.string as NSString
        host.movePointer(to: try host.point(of: "queue", in: text))
        XCTAssertEqual(text.highlightedRanges, [words.range(of: "queue")])
        host.click(try host.point(of: "queue", in: text))
        host.movePointer(to: try host.point(of: "queue", in: text, at: 0.2))
        XCTAssertEqual(text.highlightedRanges, [words.range(of: "queue")])
        host.movePointer(to: try host.point(of: "today", in: text))
        XCTAssertEqual(text.highlightedRanges, [words.range(of: "queue"), words.range(of: "today")])
        host.press(124, "\u{F703}", modifiers: [.function, .numericPad])
        XCTAssertEqual(text.highlightedRanges, [words.range(of: "books")], "The arrows lead now")
    }

    func testTheTextHasOneTipAndAReplacedWordItsOwn() async throws {
        let model = Model()
        model.hasSound = true
        let (host, text) = try await self.open(model)
        let tip = self.tip("Click a word to listen from it.", "Double-click a word or drag across a phrase to correct it.")
        XCTAssertEqual(text.toolTip, tip)
        let marked = NSMutableAttributedString(attributedString: text.attributedString())
        marked.addAttribute(.toolTip, value: "Dictionary: queue", range: (text.string as NSString).range(of: "queue"))
        text.updateDisplayedText(marked)
        host.movePointer(to: try host.point(of: "queue", in: text))
        XCTAssertEqual(text.toolTip, "Dictionary: queue")
        host.movePointer(to: try host.point(of: "today", in: text))
        XCTAssertEqual(text.toolTip, tip)
        host.movePointer(to: try host.point(of: "queue", in: text))
        XCTAssertEqual(text.highlightedRanges, [(text.string as NSString).range(of: "queue")])
        text.mouseExited(with: try XCTUnwrap(NSEvent.enterExitEvent(
            with: .mouseExited, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: host.window.windowNumber, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil)))
        XCTAssertEqual(text.toolTip, tip, "The pointer has left the text")
        XCTAssertEqual(text.highlightedRanges, [])
    }

    // MARK: - Search

    /// A page of paragraphs, or one long text, opened from a search.
    private final class SearchedModel: ObservableObject {
        @Published var words = "budget"
        @Published var entry = 1
        @Published var paragraphs: [String]
        var documentID: UUID?
        /// Its rows are built only when they come into view, as those of a file with speakers are.
        var isLong = false
        private(set) var played: [NSRange] = []

        init(_ paragraphs: [String]) { self.paragraphs = paragraphs }

        /// What the search of the whole app tells once.
        var elsewhere: String?

        func takeElsewhere() -> String? {
            defer { self.elsewhere = nil }
            return self.elsewhere
        }

        var sound: TranscriptSound {
            TranscriptSound(play: { self.played.append($0) }, setPaused: { _ in false }, isPlayerOpen: { false }, closePlayer: {})
        }
    }

    private struct SearchedPage: View {
        @ObservedObject var model: SearchedModel

        var body: some View {
            Group {
                if let documentID = self.model.documentID {
                    self.text(self.model.paragraphs[0], documentID: documentID)
                } else if self.model.isLong {
                    FluidScrollView {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            ForEach(self.model.paragraphs.indices, id: \.self) { self.text(self.model.paragraphs[$0], identity: $0) }
                        }
                        .scrolledToSearchedRow(Array(self.model.paragraphs.indices)) { self.model.paragraphs }
                    }
                } else {
                    FluidScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            ForEach(self.model.paragraphs.indices, id: \.self) { self.text(self.model.paragraphs[$0], identity: $0) }
                        }
                    }
                }
            }
            .searched(for: self.model.words, in: self.model.entry, elsewhere: { self.model.takeElsewhere() })
        }

        private func text(_ text: String, identity: Int = 0, documentID: UUID? = nil) -> some View {
            CorrectableTranscriptText(text: text, identity: "\(identity)", documentID: documentID, sound: self.model.sound,
                                      status: .constant(nil)) { _, _ in nil }
        }
    }

    private func open(_ model: SearchedModel) async throws -> PichiMeetingUIHost {
        let host = PichiMeetingUIHost(SearchedPage(model: model), size: NSSize(width: 600, height: 400))
        self.addTeardownBlock { @MainActor in host.close() }
        await host.settle(timeout: model.isLong ? 0.1 : 3) { host.transcript(showing: model.paragraphs[0]) != nil }
        return host
    }

    /// The words stand around the middle of the page, not at its edge.
    private func isInTheMiddle(_ words: String, of text: DictionarySelectableTextView, in host: PichiMeetingUIHost) -> Bool {
        guard let page = text.enclosingScrollView, let place = try? host.point(of: words, in: text) else { return false }
        let bounds = page.convert(page.bounds, to: nil)
        return abs(place.y - bounds.midY) < bounds.height / 4
    }

    /// Only the rows in sight are built. One of the words stands there too, and the phrase as it was typed far below, at the
    /// end of a paragraph that is higher than the page.
    func testThePhraseBelowComesBeforeAWordInSight() async throws {
        let told = String(repeating: "Vera told all of us about it for a long time. ", count: 60) + "Then she asked for the new budget."
        let model = SearchedModel((0..<60).map { $0 == 50 ? told : "Line \($0) is about a budget." })
        model.isLong = true
        model.elsewhere = "new budget"
        let host = try await self.open(model)
        func isShown() -> Bool { host.transcript(showing: told).map { self.isInTheMiddle("new budget", of: $0, in: host) } ?? false }
        await host.settle(timeout: 3) { isShown() }
        // Nothing takes the reader back.
        await host.settle(timeout: 0.3)
        XCTAssertTrue(isShown(), host.dump())

        // Where nobody said the phrase, the first of its words is the best there is.
        let other = SearchedModel((0..<60).map { $0 < 30 ? "Line \($0)." : "Line \($0) is about a budget." })
        other.isLong = true
        other.elsewhere = "new budget"
        let second = try await self.open(other)
        func isFirstShown() -> Bool { second.transcript(showing: other.paragraphs[30]).map { self.isInTheMiddle("budget", of: $0, in: second) } ?? false }
        await second.settle(timeout: 3) { isFirstShown() }
        XCTAssertTrue(isFirstShown(), second.dump())
    }

    /// Nobody knows which comes first: the rows in sight, or the look through the whole document.
    func testAWordInSightDoesNotEndTheSearchForThePhrase() async throws {
        let model = SearchedModel((0..<60).map { "Line \($0) is about a budget." })
        let host = try await self.open(model), text = try XCTUnwrap(host.transcript(showing: model.paragraphs[0]))
        let page = try XCTUnwrap(text.enclosingScrollView), texts = model.paragraphs + ["Vera asked for the new budget."]
        await host.settle(timeout: 0.3)
        for isRowFirst in [true, false] {
            let search = TranscriptSearch(eachWordOf: "new budget")
            if isRowFirst { search.lead(to: text) } else { XCTAssertEqual(search.firstPart(of: texts), 60) }
            await host.settle(timeout: 0.03)
            if isRowFirst { XCTAssertEqual(search.firstPart(of: texts), 60) } else { search.lead(to: text) }
            // On the way there nothing takes them back to the word that was in sight.
            page.contentView.scroll(to: NSPoint(x: 0, y: 900))
            await host.settle(timeout: 0.3)
            XCTAssertEqual(page.documentVisibleRect.minY, 900, "Row first: \(isRowFirst)")
            XCTAssertEqual(search.firstPart(of: texts), 60, "The reader is not there yet")
        }
        // After that they read, and a correction can make the phrase anywhere.
        let search = TranscriptSearch(eachWordOf: "new budget")
        search.lead(to: text)
        await host.settle(timeout: 0.1)
        XCTAssertNil(search.firstPart(of: model.paragraphs), "They have been led to the best there is")
        XCTAssertNil(search.firstPart(of: texts))
    }

    /// The places are those that the lists find: in any case, and with or without accents.
    func testSearchedWordsAreFoundAsTheListsFindThem() {
        func found(_ words: String..., in text: String) -> [String] {
            TranscriptSearch.ranges(of: words, in: text).map { (text as NSString).substring(with: $0) }
        }
        XCTAssertEqual(found("бюджет", in: "Бюджет 😀 и госбюджет, без бюджета"), ["Бюджет", "бюджет", "бюджет"])
        XCTAssertEqual(found("еще раз", in: "Ещё раз, и ещё раз"), ["Ещё раз", "ещё раз"])
        XCTAssertEqual(found("год", "бюджет", in: "Бюджет на год и бюджет"), ["Бюджет", "год", "бюджет"], "In the order of the text")
        XCTAssertEqual(found("бюджет", "бюджета", in: "Без бюджета"), ["бюджета"], "One place, marked once")
        XCTAssertEqual(found("смета", in: "Бюджет"), [])
        XCTAssertEqual(found("", in: "Бюджет"), [])
    }

    /// The search of the whole app also finds words that stand apart. A phrase that was said as it was typed comes first.
    func testWordsThatStandApartAreMarkedOneByOne() {
        func marked(_ query: String, in text: String) -> [String]? {
            TranscriptSearch(eachWordOf: query).places(in: text).map { $0.ranges.map { (text as NSString).substring(with: $0) } }
        }
        let text = "Новый план на год. Бюджет на год новый, 5 страниц."
        XCTAssertEqual(marked("бюджет новый ", in: text), ["Новый", "Бюджет", "новый"])
        XCTAssertEqual(marked(" на  год", in: text), ["на год", "на год"], "Said as it was typed")
        XCTAssertEqual(marked("в бюджет", in: text), ["Бюджет"], "A short word is everywhere")
        XCTAssertEqual(marked("страниц 5", in: text), ["5", "страниц"], "A number is not")
        XCTAssertEqual(marked("я на", in: "Я иду на работу"), ["Я", "на"], "Nothing longer was typed")
        XCTAssertNil(marked("смета", in: text))
        XCTAssertNil(marked(" ", in: text))
    }

    /// One letter is everywhere in two hours of speech, and the page still opens at once. The work itself is measured,
    /// not the time that a busy Mac takes for it.
    func testASearchForOneLetterTakesNoTime() {
        let text = String(repeating: "Сначала обсудим бюджет, потом планы команды на год. ", count: 2_200)
        let began = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        XCTAssertEqual(TranscriptSearch.ranges(of: ["о"], in: text).count, 11_000)
        XCTAssertLessThan(Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - began) / 1e9, 1)
    }

    func testAPageOpensAtTheWordsThatWereSearchedFor() async throws {
        let model = SearchedModel((0..<60).map { [30, 40].contains($0) ? "Paragraph \($0) has the Budget of a new budget." : "Paragraph \($0) has nothing." })
        let host = try await self.open(model)
        let first = try XCTUnwrap(host.transcript(showing: model.paragraphs[30]))
        await host.settle(timeout: 2) { self.isInTheMiddle("Budget", of: first, in: host) }
        XCTAssertTrue(self.isInTheMiddle("Budget", of: first, in: host))
        XCTAssertEqual(first.searchedRanges, [NSRange(location: 21, length: 6), .init(location: 37, length: 6)])
        XCTAssertEqual(first.highlightedRanges, [], "Nothing is chosen yet")
        XCTAssertEqual(host.transcript(showing: model.paragraphs[40])?.searchedRanges.count, 2)
        XCTAssertEqual(host.transcript(showing: model.paragraphs[31])?.searchedRanges, [])

        host.click(try host.point(of: "Budget", in: first))
        XCTAssertEqual(model.played, [NSRange(location: 21, length: 6)], "A found word leads to its sound like any other")

        // The reader goes on, and another update of the page does not bring them back.
        await host.settle(timeout: 0.3)
        let scroller = try XCTUnwrap(first.enclosingScrollView)
        scroller.contentView.scroll(to: .zero)
        model.paragraphs[0] = "Paragraph 0 is corrected."
        await host.settle(timeout: 1) { host.transcript(showing: "Paragraph 0 is corrected.") != nil }
        await host.settle(timeout: 0.3) { scroller.contentView.bounds.minY > 0 }
        XCTAssertEqual(scroller.contentView.bounds.minY, 0)

        model.words = "61"
        await host.settle(timeout: 1) { first.searchedRanges.isEmpty }
        XCTAssertEqual(first.searchedRanges, [], "Other words, other places")
        // The search of the whole app leads here while the page's own field still has words. Both words stand in every
        // paragraph with such a number, and the one that says them as they were typed comes first.
        model.elsewhere = "paragraph 50"
        model.words = "nothing"
        let other = try XCTUnwrap(host.transcript(showing: model.paragraphs[50]))
        await host.settle(timeout: 2) { self.isInTheMiddle("Paragraph 50", of: other, in: host) }
        XCTAssertEqual(other.searchedRanges, [NSRange(location: 0, length: 12)], "Found by the search of the whole app")
        XCTAssertTrue(self.isInTheMiddle("Paragraph 50", of: other, in: host))
        model.words = ""
        await host.settle(timeout: 0.3)
        XCTAssertEqual(other.searchedRanges, [NSRange(location: 0, length: 12)], "The page empties its field, which is no other search")
        model.words = "nothing"
        await host.settle(timeout: 1) { other.searchedRanges != [NSRange(location: 0, length: 12)] }
        XCTAssertEqual(other.searchedRanges, [NSRange(location: 17, length: 7)], "The reader searches the page again")
        model.words = ""
        await host.settle(timeout: 1) { other.searchedRanges.isEmpty }
        XCTAssertEqual(other.searchedRanges, [])
        model.elsewhere = "paragraph 50"
        model.paragraphs[0] = "Paragraph 0 is corrected again."
        await host.settle(timeout: 1) { !other.searchedRanges.isEmpty }
        XCTAssertEqual(other.searchedRanges, [NSRange(location: 0, length: 12)])
        model.entry = 2
        await host.settle(timeout: 1) { other.searchedRanges.isEmpty }
        XCTAssertEqual(other.searchedRanges, [], "Another entry was not searched for")
    }

    func testALongTranscriptOpensAtTheWordsThatWereSearchedFor() async throws {
        let model = SearchedModel([String(repeating: "Let us start with the plan. ", count: 4_000) + "And this is the budget. " + String(repeating: "That is all. ", count: 500)])
        model.documentID = UUID()
        let host = try await self.open(model)
        let text = try XCTUnwrap(host.transcript(showing: model.paragraphs[0]))
        await host.settle(timeout: 5) { (text.enclosingScrollView?.contentView.bounds.minY ?? 0) > 0 }
        XCTAssertTrue(self.isInTheMiddle("budget", of: text, in: host))
        host.click(try host.point(of: "budget", in: text))
        XCTAssertEqual(model.played, text.searchedRanges)
    }

    /// Without a pointer the reader begins at what they looked for.
    func testTheKeyboardBeginsAtTheSearchedWords() async throws {
        let model = SearchedModel(["Let us start with the new budget today."])
        let host = try await self.open(model)
        let text = try XCTUnwrap(host.transcript(showing: model.paragraphs[0]))
        host.window.makeFirstResponder(nil)
        try host.press(48, "\t")
        await host.settle(timeout: 1) { text.chosenRange != nil }
        XCTAssertEqual(text.chosenRange, NSRange(location: 26, length: 6))
        try host.press(49, " ")
        XCTAssertEqual(model.played, [NSRange(location: 26, length: 6)])
    }

    // MARK: - Keyboard, VoiceOver and copying

    func testTheSpaceBarPlaysPausesAndGoesOn() async throws {
        let model = Model()
        model.hasSound = true
        let (host, text) = try await self.open(model)
        let before = try XCTUnwrap(host.descendants(NSTextField.self).first(where: \.isEditable))
        XCTAssertTrue(host.window.makeFirstResponder(before))
        host.press(48, "\t")
        await host.settle(timeout: 1) { host.window.firstResponder === text }
        host.press(49, " ")
        XCTAssertEqual(model.played, ["Let"])
        host.press(49, " ")
        XCTAssertFalse(model.isPlaying)
        host.press(49, " ")
        XCTAssertTrue(model.isPlaying)
        XCTAssertEqual(model.played, ["Let"], "It goes on where it was paused")

        // Another word chosen while it plays: the bar pauses first and then plays from there.
        host.press(124, "\u{F703}", modifiers: [.function, .numericPad])
        host.press(49, " ")
        XCTAssertFalse(model.isPlaying)
        host.press(49, " ")
        XCTAssertEqual(model.played, ["Let", "us"])
        XCTAssertNil(host.correctionField)
    }

    /// All paragraphs have one player. The space bar plays the words of the paragraph that the reader is in.
    func testTheSpaceBarLeavesTheSoundOfAnotherParagraph() async throws {
        var played: [String] = [], isPlaying = false
        let host = PichiMeetingUIHost(Pair(sound: { text in
            TranscriptSound(play: { played.append((text as NSString).substring(with: $0)); isPlaying = true },
                            setPaused: { isPaused in
                                guard !played.isEmpty, isPlaying == isPaused else { return false }
                                isPlaying = !isPaused
                                return true
                            },
                            isPlayerOpen: { !played.isEmpty }, closePlayer: {})
        }), size: NSSize(width: 600, height: 300))
        defer { host.close() }
        await host.settle(timeout: 3) { host.transcript(showing: "Let us start.") != nil }
        let first = try XCTUnwrap(host.transcript(showing: "Hello there.")), second = try XCTUnwrap(host.transcript(showing: "Let us start."))
        host.click(try host.point(of: "Hello", in: first), throughApplication: true)
        host.click(try host.point(of: "start", in: second), throughApplication: true)
        XCTAssertEqual(played, ["Hello", "start"])
        host.press(48, "\u{19}", modifiers: .shift)
        await host.settle(timeout: 1) { first.chosenRange != nil }
        XCTAssertEqual(first.chosenRange, NSRange(location: 0, length: 5))
        host.press(49, " ")
        XCTAssertFalse(isPlaying)
        host.press(49, " ")
        XCTAssertEqual(played, ["Hello", "start", "Hello"])
    }

    /// The result of a dictation is only read, and has a caret instead of a chosen word.
    func testTheSpaceBarPlaysATextThatIsOnlyRead() async throws {
        let model = Model()
        (model.hasSound, model.isEnabled) = (true, false)
        let (host, text) = try await self.open(model)
        XCTAssertTrue(host.window.makeFirstResponder(text))
        text.setSelectedRange((text.string as NSString).range(of: "queue"))
        host.press(49, " ")
        XCTAssertEqual(model.played, ["queue"])
        host.press(49, " ")
        XCTAssertFalse(model.isPlaying)
        host.press(49, " ")
        XCTAssertTrue(model.isPlaying)
        XCTAssertEqual(model.played, ["queue"], "It goes on where it was paused")
        // A key that is held down sends its press many times.
        text.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: host.window.windowNumber, context: nil,
            characters: " ", charactersIgnoringModifiers: " ", isARepeat: true, keyCode: 49)))
        XCTAssertTrue(model.isPlaying)
        text.setSelectedRange(NSRange(location: 0, length: 0))
        host.press(49, " ")
        host.press(49, " ")
        XCTAssertEqual(model.played, ["queue", "Let"])
        XCTAssertEqual(text.string, model.text)
    }

    func testVoiceOverListensFromTheChosenWord() async throws {
        let model = Model()
        model.hasSound = true
        let (host, text) = try await self.open(model)
        XCTAssertEqual(text.accessibilityHelp(),
                       AppLocalization.text("Choose a word with the arrow keys. Press Space to listen from it or Return to correct it."))
        let actions = try XCTUnwrap(text.accessibilityCustomActions())
        XCTAssertEqual(actions.map(\.name), ["Edit text", "Listen from this word"].map { AppLocalization.text($0) })
        XCTAssertEqual(actions.last?.handler?(), true)
        XCTAssertEqual(model.played, ["Let"])
        host.click(try host.point(of: "books", in: text))
        XCTAssertEqual(text.accessibilityCustomActions()?.last?.handler?(), true)
        XCTAssertEqual(model.played, ["Let", "books", "books"])
    }

    func testDeferredCorrectionFocusDoesNotStealTheNextField() async throws {
        let model = Model(), (host, text) = try await self.open(model)
        let other = try XCTUnwrap(host.descendants(NSTextField.self).first(where: \.isEditable))
        XCTAssertTrue(text.beginInlineEdit(range: NSRange(location: 0, length: 3)))
        let field = try XCTUnwrap(host.correctionField)
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.insertText("Буква", replacementRange: editor.selectedRange())
        XCTAssertTrue(host.window.makeFirstResponder(other))
        await withCheckedContinuation { next in DispatchQueue.main.async { next.resume() } }
        let nextEditor = try XCTUnwrap(other.currentEditor())
        XCTAssertTrue(host.window.firstResponder === nextEditor)
        XCTAssertEqual(field.stringValue, "Буква")
        XCTAssertTrue(model.saved.isEmpty)
    }

    func testCorrectionInsertsEachCyrillicKeyOnceAcrossFocusRestoration() async throws {
        let model = Model()
        model.text = "Тест"
        model.teachesDictionary = false
        model.hasSound = true
        (model.isPlayerOpen, model.isPlaying) = (true, true)
        let (host, text) = try await self.open(model)

        // Deliver only these events to this window, without going through the application queue.
        func sendKey(_ code: UInt16, _ characters: String, modifiers: NSEvent.ModifierFlags = []) throws {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                let event = try XCTUnwrap(NSEvent.keyEvent(
                    with: type,
                    location: .zero,
                    modifierFlags: modifiers,
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: host.window.windowNumber,
                    context: nil,
                    characters: characters,
                    charactersIgnoringModifiers: characters,
                    isARepeat: false,
                    keyCode: code
                ))
                host.window.sendEvent(event)
            }
        }

        XCTAssertTrue(host.window.makeFirstResponder(text))
        text.selectAll(nil)
        for (original, replacement) in [("Тест", "ИБ"), ("ИБ", "ИИББ")] {
            try sendKey(36, "\r")
            let field = try XCTUnwrap(host.correctionField)
            let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
            XCTAssertEqual(editor.string, original)
            XCTAssertFalse(model.isPlaying)
            var expected = ""
            for letter in replacement {
                try sendKey(letter == "И" ? 11 : 43, String(letter), modifiers: .shift)
                expected.append(letter)
                XCTAssertEqual(editor.string, expected)
                // The first letter arrives before the field's deferred focus request.
                await withCheckedContinuation { next in DispatchQueue.main.async { next.resume() } }
                XCTAssertTrue(host.window.firstResponder === editor)
                XCTAssertEqual(field.stringValue, expected)
                XCTAssertEqual(editor.selectedRange(), NSRange(location: expected.utf16.count, length: 0))
                XCTAssertFalse(model.isPlaying)
            }
            try sendKey(36, "\r")
            await host.settle(timeout: 2) { host.correctionField == nil }
            XCTAssertNil(host.correctionField)
            XCTAssertTrue(host.window.firstResponder === text)
            XCTAssertEqual(text.string, replacement)
        }
        XCTAssertEqual(model.saved, ["Тест > ИБ", "ИБ > ИИББ"])
        XCTAssertTrue(model.isPlayerOpen)
        XCTAssertFalse(model.isPlaying)
    }

    func testWordsAreCorrectedWithoutAPointer() async throws {
        let model = Model(), (host, text) = try await self.open(model)
        let before = try XCTUnwrap(host.descendants(NSTextField.self).first(where: \.isEditable))
        XCTAssertTrue(host.window.makeFirstResponder(before))
        host.press(48, "\t")
        await host.settle(timeout: 1) { host.window.firstResponder === text }
        XCTAssertTrue(host.window.firstResponder === text, "Tab reaches the text: \(String(describing: host.window.firstResponder))")
        XCTAssertEqual(text.chosenRange.map { (text.string as NSString).substring(with: $0) }, "Let")

        func chosen() -> String? { text.chosenRange.map { (text.string as NSString).substring(with: $0) } }
        let right = "\u{F703}", left = "\u{F702}"
        for expected in ["us", "start", "with", "queue"] {
            host.press(124, right, modifiers: [.function, .numericPad])
            XCTAssertEqual(chosen(), expected)
        }
        host.press(124, right, modifiers: [.function, .numericPad, .shift])
        XCTAssertEqual(chosen(), "queue books", "Shift extends the choice")
        text.copy(nil)
        XCTAssertEqual(text.pasteboard.string(forType: .string), "queue books")
        host.press(123, left, modifiers: [.function, .numericPad, .shift])
        XCTAssertEqual(chosen(), "queue")
        host.press(124, right, modifiers: [.function, .numericPad, .shift])

        host.press(36, "\r")
        await host.settle(timeout: 1) { host.correctionField != nil }
        let field = try XCTUnwrap(host.correctionField, "Return opens the chosen words")
        XCTAssertEqual(field.stringValue, "queue books")
        try host.type("QuickBooks", into: field)
        model.isStoring = true
        host.pressReturn()
        XCTAssertEqual(chosen(), "QuickBooks", "The keyboard is at its place at once")
        host.press(124, right, modifiers: [.function, .numericPad])
        XCTAssertEqual(chosen(), "today")
        host.press(36, "\r")
        model.isStoring = false
        await host.settle(timeout: 2) { host.correctionField?.stringValue == "today" }
        XCTAssertEqual(host.correctionField?.stringValue, "today", "The next word opens once the last one is stored")
        XCTAssertEqual(model.saved, ["queue books > QuickBooks"])
        host.press(53, "\u{1b}")
        XCTAssertTrue(host.window.firstResponder === text, "The keyboard stays in the text")
        XCTAssertEqual(chosen(), "today", "And at its place")
        host.press(53, "\u{1b}")
        XCTAssertNil(text.chosenRange, "Escape drops the choice")
        XCTAssertEqual(model.closes, 0)
        host.press(53, "\u{1b}")
        XCTAssertEqual(model.closes, 1, "Without a choice it is meant for the page")
    }

    func testUpAndDownWalkBetweenLines() async throws {
        let model = Model()
        model.text = Array(repeating: "слово и ещё одно слово", count: 20).joined(separator: ", ") + "."
        let (host, text) = try await self.open(model)
        XCTAssertTrue(host.window.makeFirstResponder(text))
        let words = DictionaryInlineTextEdit.wordRanges(in: text.string)
        host.press(124, "\u{F703}")
        XCTAssertEqual(text.chosenRange, words[0], "The first key chooses the first word")
        host.press(125, "\u{F701}")
        let below = try XCTUnwrap(text.chosenRange)
        XCTAssertGreaterThan(below.location, words[4].location, "Down goes to the next line")
        host.press(126, "\u{F700}")
        XCTAssertEqual(text.chosenRange, words[0])
        text.selectAll(nil)
        XCTAssertEqual(text.chosenRange, NSRange(location: 0, length: text.string.utf16.count))
        text.copy(nil)
        XCTAssertEqual(text.pasteboard.string(forType: .string), text.string, "A piece too long for the field is still copied")
    }

    func testVoiceOverOpensTheWordsWithAnAction() async throws {
        let model = Model(), (_, text) = try await self.open(model)
        let action = try XCTUnwrap(text.accessibilityCustomActions()?.first)
        XCTAssertEqual(action.name, AppLocalization.text("Edit text"))
        XCTAssertEqual(text.accessibilityHelp(), AppLocalization.text("Choose a word with the arrow keys and press Return to correct it."))
        XCTAssertEqual(action.handler?(), true)
        XCTAssertTrue(text.window?.firstResponder === text)
        XCTAssertEqual(text.chosenRange, NSRange(location: 0, length: 3))
    }

    func testTheOwnersMenuAsksForAWordAndTheTextOffersOnlyCopying() async throws {
        let model = Model()
        model.usesOwnerMenu = true
        let (host, text) = try await self.open(model)
        func menu(at phrase: String) throws -> NSMenu? {
            text.menu(for: try XCTUnwrap(NSEvent.mouseEvent(
                with: .rightMouseDown, location: host.point(of: phrase, in: text), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: host.window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1)))
        }
        XCTAssertNil(try menu(at: "queue"), "The owner's own menu opens there")
        model.editRequest += 1
        await host.settle(timeout: 1) { host.correctionField != nil }
        XCTAssertEqual(host.correctionField?.stringValue, "queue", "The word the menu was opened on")
        host.press(53, "\u{1b}")
        await host.settle(timeout: 1) { host.correctionField == nil }

        // A word that was clicked, to listen from it for instance, takes nothing from that menu, there or at another word.
        for word in ["queue", "today"] {
            host.click(try host.point(of: "queue", in: text), throughApplication: true)
            XCTAssertNil(try menu(at: word), word)
            model.editRequest += 1
            await host.settle(timeout: 1) { host.correctionField != nil }
            XCTAssertEqual(host.correctionField?.stringValue, word)
            host.press(53, "\u{1b}")
            await host.settle(timeout: NSEvent.doubleClickInterval + 0.2)
        }

        text.selectAll(nil)
        XCTAssertEqual(try menu(at: "queue")?.items.map(\.title), [AppLocalization.text("Copy")])

        // A text without such an owner offers the word itself.
        host.press(53, "\u{1b}")
        XCTAssertNil(text.chosenRange)
        model.usesOwnerMenu = false
        await host.settle(timeout: 0.3)
        let own = try XCTUnwrap(menu(at: "books"))
        XCTAssertEqual(text.chosenRange, (text.string as NSString).range(of: "books"), "A right click takes the word under it")
        own.performActionForItem(at: try XCTUnwrap(own.items.firstIndex { $0.title == AppLocalization.text("Copy") }, "\(own.items.map(\.title))"))
        XCTAssertEqual(text.pasteboard.string(forType: .string), "books")
        own.performActionForItem(at: try XCTUnwrap(own.items.firstIndex { $0.title == AppLocalization.text("Edit selected word") }, "\(own.items.map(\.title))"))
        await host.settle(timeout: 1) { host.correctionField != nil }
        XCTAssertEqual(host.correctionField?.stringValue, "books")
        host.press(53, "\u{1b}")
        await host.settle(timeout: 1) { host.correctionField == nil }

        // Within the chosen words the menu is about all of them. Beside them it lets go of them.
        for (place, expected) in [("queue", "Let us start with queue books today."), ("today", "today")] {
            text.selectAll(nil)
            if place == "today" { host.press(123, "\u{F702}", modifiers: [.function, .numericPad]) }
            let offered = try XCTUnwrap(menu(at: place))
            offered.performActionForItem(at: try XCTUnwrap(offered.items.firstIndex { $0.title == AppLocalization.text("Copy") }))
            XCTAssertEqual(text.pasteboard.string(forType: .string), expected)
        }
        XCTAssertEqual(try menu(at: "start")?.items.first?.title, AppLocalization.text("Copy"))
        XCTAssertEqual(text.chosenRange, (text.string as NSString).range(of: "start"), "A second right click takes its own word")
    }

    /// A text that is only read can still teach the dictionary: the word under the pointer or the selected phrase.
    func testTheTextsOwnMenuTeachesTheDictionary() async throws {
        let words = "Let us start with queue books today." as NSString
        var asked: [String] = []
        let transcript = DictionarySelectableTranscript(text: NSAttributedString(string: words as String)) { asked.append(words.substring(with: $0)) }
        let host = PichiMeetingUIHost(transcript.frame(width: 400), size: NSSize(width: 500, height: 200))
        defer { host.close() }
        await host.settle(timeout: 2) { host.transcript(showing: words as String) != nil }
        let text = try XCTUnwrap(host.transcript(showing: words as String), host.dump())
        func teach(at phrase: String) throws {
            let menu = try XCTUnwrap(host.contextMenu(at: host.point(of: phrase, in: text)))
            let title = AppLocalization.text("Correct word in dictionary…")
            menu.performActionForItem(at: try XCTUnwrap(menu.items.firstIndex { $0.title == title }, "\(menu.items.map(\.title))"))
        }
        try teach(at: "start")
        text.setSelectedRange(words.range(of: "queue books"))
        try teach(at: "queue")
        XCTAssertEqual(asked, ["start", "queue books"])
    }

    /// The field is taller than the line it stands in. Dictation goes to it on the first and the last line too.
    func testTheFieldTakesDictationOnEveryLine() async throws {
        let model = Model()
        for (source, word) in [("Agreed.", "Agreed"), (String(repeating: "Let us start with queue books today. ", count: 8) + "Agreed.", "Let")] {
            model.text = source
            let (host, text) = try await self.open(model)
            let field = try await host.openCorrection(of: word, in: text)
            await host.settle(timeout: 0.3)
            XCTAssertTrue(DictationTextTarget.accepts(try XCTUnwrap(field.currentEditor() as? NSTextView)), source)
            host.press(53, "\u{1b}")
            await host.settle(timeout: 1) { host.correctionField == nil }
        }
    }

    // MARK: - Dictionary

    /// The offer comes with the corrected words, so a correction that is undone before it is stored does not bring it back.
    func testTheDictionaryIsOfferedAWordOnceAndOnlyWhereItMayLearn() async throws {
        let model = Model(), (host, text) = try await self.open(model)
        try host.type("QuickBooks", into: try await host.openCorrection(of: "queue", in: text))
        model.isStoring = true
        host.pressReturn()
        await host.settle(timeout: 1) { model.status != nil }
        XCTAssertEqual(model.status?.candidate.correctedText, "QuickBooks")
        model.status = nil
        model.isStoring = false
        await host.settle(timeout: 2) { model.saved.count == 1 && host.correctionField == nil }
        XCTAssertNil(model.status)

        model.teachesDictionary = false
        await host.settle(timeout: 0.2)
        try host.type("Skype", into: try await host.openCorrection(of: "books", in: text))
        host.pressReturn()
        await host.settle(timeout: 2) { model.saved.count == 2 && host.correctionField == nil }
        XCTAssertEqual(model.saved, ["queue > QuickBooks", "books > Skype"])
        XCTAssertNil(model.status)
    }

    func testASavedCorrectionOffersToRecordThePronunciation() async throws {
        let model = Model(), (host, text) = try await self.open(model)
        var requests: [DictionaryWordTrainingRequest] = []
        let observer = NotificationCenter.default.addObserver(forName: .openDictionaryWordTraining, object: nil, queue: nil) { note in
            MainActor.assumeIsolated { if let request = note.object as? DictionaryWordTrainingRequest { requests.append(request) } }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        host.drag(from: try host.point(of: "queue", in: text), to: try host.point(of: "books", in: text))
        await host.settle(timeout: 2) { host.correctionField != nil }
        try host.type("QuickBooks", into: try XCTUnwrap(host.correctionField))
        host.pressReturn()
        await host.settle(timeout: 2) { model.status != nil }
        XCTAssertEqual(model.status?.candidate.correctedText, "QuickBooks")

        await host.settle(timeout: 0.3)
        let line = host.frameInWindow(text)
        for point in host.candidatePoints(in: NSRect(x: line.maxX - 120, y: line.minY - 24, width: 120, height: 18)) where requests.isEmpty {
            host.click(point)
            await host.settle(timeout: 0.1) { !requests.isEmpty }
        }
        XCTAssertEqual(requests.map(\.candidate.correctedText), ["QuickBooks"], host.dump())
        XCTAssertEqual(requests.map(\.candidate.heardText), ["queue books"])
        XCTAssertNil(model.status, "The offer goes once it is taken")
    }

    /// A paragraph of a meeting has its own buttons. The offer is one more of them, on the paragraph it belongs to.
    func testAmongAParagraphsButtonsTheOfferIsOnlyAButton() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let candidate = AutomaticDictionaryCorrectionCandidate(heardText: "queue books", correctedText: "QuickBooks")
        let status = TranscriptCorrectionStatus(identity: "first", candidate: candidate)
        for (identity, isShown) in [("first", true), ("second", false)] {
            let host = PichiMeetingUIHost(
                TranscriptCorrectionOffer(identity: identity, status: .constant(status), isAmongButtons: true),
                size: NSSize(width: 400, height: 40))
            defer { host.close() }
            await host.settle(timeout: 0.4)
            let texts = AccessibilityTree.texts(under: host.view)
            XCTAssertEqual(texts.contains(AppLocalization.text("Record pronunciation")), isShown, "\(identity): \(texts)")
            XCTAssertFalse(texts.contains(AppLocalization.text("Correction saved")), "The corrected text stands right there: \(texts)")
        }
    }

    func testAnOfferUnderAnotherTextIsNotShownHere() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let model = Model(), (host, _) = try await self.open(model)
        let candidate = AutomaticDictionaryCorrectionCandidate(heardText: "queue books", correctedText: "QuickBooks")
        func isOffered() -> Bool { AccessibilityTree.texts(under: host.view).contains(AppLocalization.text("Record pronunciation")) }
        model.status = TranscriptCorrectionStatus(identity: "another", candidate: candidate)
        await host.settle(timeout: 0.4)
        XCTAssertFalse(isOffered())
        model.status = TranscriptCorrectionStatus(identity: "first", candidate: candidate)
        await host.settle(timeout: 2, until: isOffered)
        XCTAssertTrue(isOffered())
    }
}
