@testable import PichiVoiceMobile
import SwiftUI
import UIKit
import XCTest

/// The native text of a paragraph in a window: pointing at words, their menu and typing in place.
@MainActor
final class MobileTranscriptTextTests: XCTestCase {
    func testReadsAsOneTextAndUnderlinesCorrectedWords() async throws {
        let fixture = try await MobileWordFixture("Откройте Пичи сегодня.", for: self), stage = try Stage(fixture)
        defer { stage.close() }
        XCTAssertEqual(stage.view.textView.text, "Откройте Пичи сегодня.")
        XCTAssertEqual(stage.underlined, [])
        XCTAssertTrue(stage.view.isAccessibilityElement)
        XCTAssertEqual(stage.view.accessibilityLabel, "Откройте Пичи сегодня.")
        XCTAssertEqual(stage.view.accessibilityTraits, .staticText)
        var opened = 0
        stage.view.opens { opened += 1 }
        let action = try XCTUnwrap(stage.view.accessibilityCustomActions?.first)
        XCTAssertEqual(action.name, AppLocalization.text("Edit text"))
        XCTAssertEqual(action.actionHandler?(action), true)
        XCTAssertTrue(stage.view.accessibilityActivate())
        XCTAssertEqual(opened, 2, "Without pointing at words the whole text opens")

        try fixture.correct("Пичи", in: 0, to: "Pichi")
        stage.show()
        XCTAssertEqual(stage.underlined, ["Pichi"])
        XCTAssertEqual(stage.view.accessibilityLabel, "Откройте Pichi сегодня.")
    }

    func testFindsTheWordUnderAFingerAndNothingAwayFromText() async throws {
        let text = "Коллеги, откройте приложение и посмотрите запись целиком."
        let fixture = try await MobileWordFixture(text, for: self), stage = try Stage(fixture, width: 220)
        defer { stage.close() }
        for word in ["Коллеги", "откройте", "приложение", " и ", "запись", "целиком"] {
            var place = try fixture.place(of: word, in: 0)
            if word == " и " { place = NSRange(location: place.location + 1, length: 1) }
            let rect = try stage.rect(of: place)
            for x in [rect.minX + 1, rect.midX, rect.maxX - 1] {
                XCTAssertEqual(stage.view.word(at: CGPoint(x: x, y: rect.midY)), place, "\(word) at \(x)")
            }
        }
        let last = try stage.rect(of: fixture.place(of: "целиком", in: 0))
        XCTAssertGreaterThan(last.minY, 0, "The text takes several lines")
        XCTAssertNil(stage.view.word(at: CGPoint(x: last.maxX + 40, y: last.midY)))
        XCTAssertNil(stage.view.word(at: CGPoint(x: last.midX, y: last.maxY + 40)))
    }

    func testATapMarksTheWordAndItsMenuCorrectsIt() async throws {
        let fixture = try await MobileWordFixture("Назначили Эликвиз на месяц.", for: self), stage = try Stage(fixture)
        defer { stage.close() }
        let place = try fixture.place(of: "Эликвиз", in: 0)
        let pointing = stage.view.point(at: place)
        XCTAssertEqual(stage.view.marked, place, "The word answers at once")
        await pointing.value
        XCTAssertEqual(stage.choices, ["Эликвис", AppLocalization.text("transcript.word.correct")])
        try stage.choose("Эликвис")
        XCTAssertEqual(stage.view.textView.text, "Назначили Эликвис на месяц.")
        stage.view.menu?.contextMenuInteraction?.dismissMenu()
        try await stage.wait("the menu to close") { stage.view.menu == nil && stage.view.marked == nil }

        await fixture.words.settle()
        await stage.view.point(at: place).value
        let back = AppLocalization.format("transcript.word.restore", "Эликвиз")
        XCTAssertEqual(stage.choices.suffix(2), [AppLocalization.text("transcript.word.correct"), back])
        try stage.choose(back)
        await fixture.words.settle()
        XCTAssertEqual(stage.view.textView.text, "Назначили Эликвиз на месяц.")
    }

    /// Where the system then draws the menu is checked on the screen, by the UI tests.
    func testTheMenuStandsBesideItsWordOnTheRoomierSide() async throws {
        let fixture = try await MobileWordFixture("Назначили Эликвиз на месяц.", for: self), stage = try Stage(fixture)
        defer { stage.close() }
        let place = try fixture.place(of: "Эликвиз", in: 0), height = stage.view.window?.bounds.height ?? 0
        for part in [0.2, 0.8] {
            stage.view.frame.origin.y = height * part
            await stage.view.point(at: place).value
            let word = try stage.rect(of: place), menu = try XCTUnwrap(stage.view.menu)
            XCTAssertFalse(menu.frame.intersects(word))
            XCTAssertEqual(menu.frame.midY > word.midY, part < 0.5)
            XCTAssertEqual(menu.frame.midX, word.midX, accuracy: 1)
            menu.contextMenuInteraction?.dismissMenu()
            try await stage.wait("the menu to close") { stage.view.menu == nil }
        }
    }

    func testAWordThatMovedWhileItsMenuWasOpenIsNotTakenForAnother() async throws {
        let fixture = try await MobileWordFixture("Откройте Пичи и ксорелто.", for: self), stage = try Stage(fixture)
        defer { stage.close() }
        let place = try fixture.place(of: "ксорелто", in: 0)
        await stage.view.point(at: place).value
        try fixture.correct("Пичи", in: 0, to: "Pichi Voice")
        stage.show()
        try stage.choose(AppLocalization.text("transcript.word.correct"))
        XCTAssertNil(stage.view.editing)
        XCTAssertFalse(stage.view.textView.isEditable)
        XCTAssertEqual(stage.view.textView.text, "Откройте Pichi Voice и ксорелто.")
    }

    /// The dictionary takes a moment to answer, and an earlier word may change just before that or meanwhile.
    func testAWordThatMovedBeforeItsMenuOpenedIsNotTakenForAnother() async throws {
        for isAsked in [false, true] {
            let fixture = try await MobileWordFixture("Пичи напомнил Эликвиз Эликвиз.", for: self), stage = try Stage(fixture)
            defer { stage.close() }
            var place = try fixture.place(of: "Эликвиз", in: 0)
            place.location += 8
            let pointing = stage.view.point(at: place)
            if isAsked { await Task.yield() }
            try fixture.correct("Пичи", in: 0, to: "Pichi Record")
            XCTAssertEqual(try fixture.place(of: "Эликвиз", in: 0), place, "The first one stands where the second one was")
            stage.show()
            await pointing.value
            XCTAssertEqual(stage.choices, [])
            XCTAssertNil(stage.view.marked)

            place.location += 8
            await stage.view.point(at: place).value
            XCTAssertEqual(stage.view.marked, place)
            XCTAssertEqual(stage.choices.first, "Эликвис", "The next touch is answered")
            await fixture.words.settle()
        }
    }

    func testAWordIsTypedInItsPlaceAndReturnSavesIt() async throws {
        let fixture = try await MobileWordFixture("Откройте Пичи сегодня.", for: self), stage = try Stage(fixture)
        defer { stage.close() }
        let view = stage.view, place = try fixture.place(of: "Пичи", in: 0)
        view.rewrite(place)
        XCTAssertTrue(view.textView.isFirstResponder && view.textView.isEditable)
        XCTAssertEqual(view.textView.selectedRange, place, "The first letter replaces the word")
        XCTAssertTrue(fixture.words.isEditing)
        XCTAssertFalse(view.isAccessibilityElement, "The field itself is read out")
        for (range, isAllowed) in [(place, true), (NSRange(location: 0, length: 1), false), (NSRange(location: place.upperBound, length: 1), false)] {
            XCTAssertEqual(view.textView(view.textView, shouldChangeTextIn: range, replacementText: "а"), isAllowed, "\(range)")
        }
        view.textView.insertText("Pichi Voice")
        XCTAssertEqual(view.textView.text, "Откройте Pichi Voice сегодня.")
        XCTAssertEqual(view.marked, NSRange(location: 9, length: 11))
        view.textView.selectedRange = NSRange(location: 0, length: 20)
        XCTAssertEqual(view.textView.selectedRange, NSRange(location: 9, length: 11), "The selection stays inside the word")
        XCTAssertFalse(view.textView(view.textView, shouldChangeTextIn: NSRange(location: 20, length: 0), replacementText: "\n"))

        XCTAssertFalse(view.textView.isEditable || view.textView.isFirstResponder || fixture.words.isEditing)
        XCTAssertNil(view.marked)
        XCTAssertEqual(view.textView.text, "Откройте Pichi Voice сегодня.", "The former text never shows again")
        await fixture.words.settle()
        let saved = try await fixture.savedTexts()
        XCTAssertEqual(saved, ["Откройте Pichi Voice сегодня."])
        XCTAssertEqual(fixture.dictionary.words.map(\.replacement), ["Pichi"], "What is typed beside the word belongs only to its place")
    }

    func testEscapeOrAnEmptyWordChangesNothing() async throws {
        let fixture = try await MobileWordFixture("Откройте Пичи сегодня.", for: self), stage = try Stage(fixture)
        defer { stage.close() }
        let view = stage.view, place = try fixture.place(of: "Пичи", in: 0)
        view.rewrite(place)
        view.textView.insertText("Pichi")
        view.finishEditing(saving: false)
        XCTAssertEqual(view.textView.text, fixture.original[0])
        view.rewrite(place)
        view.finishEditing(saving: false)
        XCTAssertEqual(view.textView.selectedRange.length, 0, "The next tap opens a menu again")
        view.rewrite(place)
        view.textView.insertText(" ")
        view.finishEditing()
        XCTAssertEqual(view.textView.text, fixture.original[0])
        await fixture.words.settle()
        XCTAssertEqual(fixture.accepted, [])
        XCTAssertNil(fixture.words.notice)
    }

    func testAnotherCorrectionShowsWhenTypingIsDone() async throws {
        let fixture = try await MobileWordFixture("Откройте Пичи и ксорелто.", for: self), stage = try Stage(fixture)
        defer { stage.close() }
        try stage.view.rewrite(fixture.place(of: "ксорелто", in: 0))
        try fixture.correct("Пичи", in: 0, to: "Pichi Voice")
        stage.show()
        XCTAssertEqual(stage.view.textView.text, fixture.original[0], "Typing is not disturbed")
        stage.view.textView.insertText("Ксарелто")
        stage.view.finishEditing()
        XCTAssertEqual(stage.view.textView.text, "Откройте Pichi Voice и Ксарелто.")
        await fixture.words.settle()
        let saved = try await fixture.savedTexts()
        XCTAssertEqual(saved, ["Откройте Pichi Voice и Ксарелто."])
    }

    func testEveryParagraphHasItsOwnHeight() async throws {
        let fixture = try await MobileWordFixture("Да.", "Второму абзацу в такой узкой колонке нужны три или четыре строки.", for: self)
        let views = fixture.words.paragraphs.map { paragraph in
            let view = MobileTranscriptTextView(paragraph, words: fixture.words)
            view.show(paragraph, in: Stage.style)
            return view
        }
        let heights = views.map { $0.height(for: 200) }
        XCTAssertGreaterThan(heights[1], heights[0] * 2.5)
        XCTAssertEqual(views.map { $0.height(for: 200) }, heights)
        XCTAssertLessThan(views[1].height(for: 600), heights[1])
    }

    func testTheTextMakesRoomForALongerWord() async throws {
        let fixture = try await MobileWordFixture("Пичи.", for: self), stage = try Stage(fixture, width: 200)
        defer { stage.close() }
        let before = stage.view.height(for: 200)
        try stage.view.rewrite(fixture.place(of: "Пичи", in: 0))
        stage.view.textView.insertText("Название, которому нужны две или три строки")
        XCTAssertGreaterThan(stage.view.height(for: 200), before * 1.8)
        stage.view.finishEditing(saving: false)
        XCTAssertEqual(stage.view.height(for: 200), before)
    }

    func testSelectedWordsAreRewrittenAsOneAndCopiedAsPlainText() async throws {
        let fixture = try await MobileWordFixture("Откройте Пичи Войс сегодня.", for: self), stage = try Stage(fixture)
        defer { stage.close() }
        let view = stage.view, text = fixture.original[0] as NSString
        let menu = view.textView(view.textView, editMenuForTextIn: text.range(of: "ичи Во"), suggestedActions: [UIAction(title: "Copy") { _ in }])
        XCTAssertEqual(menu?.children.map(\.title), [AppLocalization.text("transcript.word.correct"), "Copy"])
        try XCTUnwrap(menu?.children.first as? UIAction).performWithSender(nil, target: nil)
        XCTAssertEqual(view.textView.selectedRange, text.range(of: "Пичи Войс"), "Whole words")
        view.finishEditing()

        view.textView.selectedRange = text.range(of: "Откройте")
        view.textView.copy(nil)
        XCTAssertEqual(UIPasteboard.general.string, "Откройте")
        XCTAssertFalse(UIPasteboard.general.contains(pasteboardTypes: ["public.rtf", "com.apple.flat-rtfd"]))
    }

    func testNoticeTimerFollowsThePressAndAccessibilityChanges() async throws {
        let fixture = try await MobileWordFixture("Пичи.", for: self), words = fixture.words
        func dismissal(voiceOver: Bool = false, switchControl: Bool = false, size: DynamicTypeSize = .large,
                       pressing: Bool = false) -> (showsClose: Bool, timerID: UUID?) {
            MobileTranscriptNotice.dismissal(for: words.notice, voiceOver: voiceOver, switchControl: switchControl,
                                             typeSize: size, pressing: pressing)
        }
        XCTAssertNil(dismissal().timerID)
        try fixture.correct("Пичи", in: 0, to: "Pichi")
        await words.settle()
        let id = try XCTUnwrap(words.notice?.id)
        XCTAssertEqual(dismissal().timerID, id)
        XCTAssertNil(dismissal(pressing: true).timerID)
        XCTAssertFalse(dismissal(pressing: true).showsClose, "The buttons must not move under the finger")
        for mode in [dismissal(voiceOver: true), dismissal(switchControl: true), dismissal(size: .accessibility1)] {
            XCTAssertTrue(mode.showsClose)
            XCTAssertNil(mode.timerID)
        }
        XCTAssertEqual(dismissal(size: .xxxLarge).timerID, id)

        words.correct("missing", at: NSRange(location: 0, length: 7), of: words.paragraphs[0].id, to: "other")
        let error = try XCTUnwrap(words.notice)
        XCTAssertNotEqual(error.id, id)
        XCTAssertFalse(error.canUndo)
        XCTAssertFalse(dismissal(voiceOver: true).showsClose)
        XCTAssertEqual(dismissal(voiceOver: true).timerID, error.id, "A message without actions still leaves by itself")
    }

    func testNarrowNoticeMakesRoomForUndoCloseAndTheDictionaryOffer() async throws {
        let fixture = try await MobileWordFixture("Назначили Эликвиз.", for: self)
        try fixture.correct("Эликвиз", in: 0, to: "Эликвис")
        await fixture.words.settle()
        XCTAssertNotNil(fixture.words.notice?.list)
        func measure(_ width: CGFloat, _ size: DynamicTypeSize) -> CGSize {
            let host = UIHostingController(rootView: MobileTranscriptNotice(words: fixture.words).dynamicTypeSize(size))
            host.safeAreaRegions = []
            return host.sizeThatFits(in: CGSize(width: width, height: 2_000))
        }
        let wide = measure(720, .large), narrow = measure(320, .accessibility5)
        XCTAssertGreaterThanOrEqual(wide.height, 44)
        XCTAssertLessThan(wide.height, 2 * 44, "The ordinary line stays compact")
        XCTAssertLessThanOrEqual(narrow.width, 320)
        XCTAssertGreaterThan(narrow.height, 3 * 44, "Room for the large message and actions")
        XCTAssertLessThan(narrow.height, 568, "The notice must leave room for the transcript on a narrow phone")
        fixture.words.undoNotice()
        await fixture.words.settle()
        let saved = try await fixture.savedTexts()
        XCTAssertEqual(saved, fixture.original)
        XCTAssertNil(fixture.words.notice)
    }

    /// Whoever comes back to the recording is not told of an old correction.
    func testTheLineLeavesWithThePage() async throws {
        let fixture = try await MobileWordFixture("Откройте Пичи сегодня.", for: self), stage = try Stage(fixture)
        defer { stage.close() }
        stage.open(UIHostingController(rootView: MobileTranscriptNotice(words: fixture.words)))
        try fixture.correct("Пичи", in: 0, to: "Pichi")
        await fixture.words.settle()
        XCTAssertNotNil(fixture.words.notice)
        stage.open(UIViewController())
        try await stage.wait("the line to leave") { fixture.words.notice == nil }
    }

    func testLeavingThePageSavesTheWordBeingTyped() async throws {
        let fixture = try await MobileWordFixture("Откройте Пичи сегодня.", for: self), stage = try Stage(fixture)
        defer { stage.close() }
        try stage.view.rewrite(fixture.place(of: "Пичи", in: 0))
        stage.view.textView.insertText("Pichi")
        MobileTranscriptText.dismantleUIView(stage.view, coordinator: ())
        await fixture.words.settle()
        let saved = try await fixture.savedTexts()
        XCTAssertEqual(saved, ["Откройте Pichi сегодня."])
    }

    /// Another window may change the account while this one still shows the keyboard.
    func testAChangeOfTheAccountSavesTheWordBeingTyped() async throws {
        let fixture = try await MobileWordFixture("Откройте Пичи сегодня.", for: self), stage = try Stage(fixture)
        defer { stage.close() }
        try stage.view.rewrite(fixture.place(of: "Пичи", in: 0))
        stage.view.textView.insertText("Pichi")
        await fixture.words.saveBeforePrivateProfileTransition()
        let saved = try await fixture.savedTexts()
        XCTAssertEqual(saved, ["Откройте Pichi сегодня."])
        XCTAssertNil(stage.view.editing)
        XCTAssertFalse(fixture.words.isEditing)
    }
}

/// The first paragraph of a recording in a window of its own.
@MainActor
private final class Stage {
    let view: MobileTranscriptTextView
    private let fixture: MobileWordFixture
    private let window: UIWindow
    private weak var previous: UIWindow?
    static let style = MobileTranscriptTextView.Style(font: .systemFont(ofSize: 17), spacing: 4, radius: 6, text: .black, accent: .blue)

    init(_ fixture: MobileWordFixture, width: CGFloat = 340) throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        self.previous = scene.windows.first(where: \.isKeyWindow)
        self.fixture = fixture
        self.view = MobileTranscriptTextView(fixture.words.paragraphs[0], words: fixture.words)
        self.window = UIWindow(windowScene: scene)
        self.window.rootViewController = UIViewController()
        self.window.makeKeyAndVisible()
        self.window.rootViewController?.view.addSubview(self.view)
        self.show()
        self.view.frame = CGRect(x: 20, y: 160, width: width, height: self.view.height(for: width))
        self.window.layoutIfNeeded()
    }

    func close() {
        self.view.finishEditing(saving: false)
        self.window.isHidden = true
        self.window.rootViewController = nil
        self.previous?.makeKey()
    }

    func open(_ page: UIViewController) {
        self.window.rootViewController = page
        self.window.layoutIfNeeded()
    }

    /// What the page does when the text changes.
    func show() { self.view.show(self.fixture.words.paragraphs[0], in: Self.style) }

    func rect(of place: NSRange) throws -> CGRect {
        let text = self.view.textView
        let start = try XCTUnwrap(text.position(from: text.beginningOfDocument, offset: place.location))
        let end = try XCTUnwrap(text.position(from: start, offset: place.length))
        return try text.firstRect(for: XCTUnwrap(text.textRange(from: start, to: end)))
    }

    var underlined: [String] {
        guard let text = self.view.textView.attributedText else { return [] }
        var words: [String] = []
        text.enumerateAttribute(.underlineStyle, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            if value != nil { words.append((text.string as NSString).substring(with: range)) }
        }
        return words
    }

    private var actions: [UIAction] {
        (self.view.menu?.menu?.children ?? []).flatMap { ($0 as? UIMenu)?.children ?? [$0] }.compactMap { $0 as? UIAction }
    }

    var choices: [String] { self.actions.map(\.title) }

    func choose(_ title: String) throws {
        try XCTUnwrap(self.actions.first { $0.title == title }, "\(title) in \(self.choices)").performWithSender(nil, target: nil)
    }

    func wait(_ what: String, until isDone: () -> Bool) async throws {
        for _ in 0..<200 where !isDone() { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(isDone(), "Waited for \(what)")
    }
}
