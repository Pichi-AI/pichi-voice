import ApplicationServices
@testable import FluidVoice_Debug
import Foundation
import XCTest

#if DEBUG
/// A formatted editor of a Chromium program: its offsets leave out line breaks of the value it reports.
final class RichEditor {
    /// The text at the editor's own offsets, and where each paragraph ends in it.
    var paragraphs: [String]
    var selection: NSRange
    var typed: [String] = []
    var selections: [NSRange] = []
    var ignoresTyping = false, ignoresSelection = false, isFocused = true
    /// Reads that still show the state from before the last action.
    var delay = 0
    var seconds: TimeInterval = 0
    private var late: [DictionaryCorrectionSnapshot] = []
    var onSelect: ((RichEditor) -> Void)?
    var onType: ((RichEditor) -> Void)?

    init(_ paragraphs: [String], caret: Int) {
        self.paragraphs = paragraphs
        self.selection = .init(location: caret, length: 0)
    }

    var flat: String { self.paragraphs.joined() }
    var value: String { self.paragraphs.joined(separator: "\n") }
    private var now: DictionaryCorrectionSnapshot { .init(value: self.value, selection: self.selection, focused: self.isFocused, isRich: true) }
    private func hold() { self.late = Array(repeating: self.now, count: self.delay) }

    func snapshot() -> DictionaryCorrectionSnapshot { self.late.isEmpty ? self.now : self.late.removeFirst() }

    func text(_ range: NSRange) -> String? {
        range.location >= 0 && NSMaxRange(range) <= self.flat.utf16.count ? (self.flat as NSString).substring(with: range) : nil
    }

    func insert(_ text: String) {
        var start = 0
        for index in self.paragraphs.indices {
            let length = self.paragraphs[index].utf16.count
            if self.selection.location >= start, NSMaxRange(self.selection) <= start + length {
                let local = NSRange(location: self.selection.location - start, length: self.selection.length)
                self.paragraphs[index] = (self.paragraphs[index] as NSString).replacingCharacters(in: local, with: text)
                // A selection up to the end of a paragraph reaches the next one, as measured in Chromium.
                if local.length > 0, NSMaxRange(local) == length, index + 1 < self.paragraphs.count {
                    self.paragraphs[index] += self.paragraphs.remove(at: index + 1)
                }
                break
            }
            start += length
        }
        self.selection = .init(location: self.selection.location + text.utf16.count, length: 0)
    }

    func field(canWrite: @escaping () -> Bool = { true }, pause: @escaping () -> Void = {}) -> DictionaryCorrectionRichField {
        .init(
            canWrite: canWrite,
            read: self.snapshot,
            string: self.text,
            selected: { self.text(self.selection) },
            select: { range in
                self.selections.append(range)
                guard !self.ignoresSelection else { return true }
                self.hold()
                self.selection = range
                self.onSelect?(self)
                return true
            },
            type: { word in
                self.typed.append(word)
                guard !self.ignoresTyping else { return true }
                self.hold()
                self.insert(word)
                self.onType?(self)
                return true
            },
            pause: pause,
            elapsed: { self.seconds }
        )
    }
}

@MainActor
final class PichiDictionaryRichFieldTests: XCTestCase {
    private let paragraphs = ["Работу делал кодекс, а кодекс молчал.", "Ещё кодекс.", "Именно как кодекс работал, конец"]

    private func plan(_ editor: RichEditor, heard: String = "кодекс", fixed: String = "Codex") throws -> DictionaryCorrectionReplacementPlan {
        let value = editor.value
        return try XCTUnwrap(DictionaryCorrectionReplacementPlan(sourceText: value,
            range: (value as NSString).range(of: heard),
            replacement: fixed,
            matchingCaseVariants: true))
    }

    /// The lines a partial write says it has left in the field.
    private func written(_ outcome: DictionaryCorrectionWrite) throws -> [String] {
        var text: String?
        if case let .partial(plan) = outcome { text = plan.text }
        return try XCTUnwrap(text).components(separatedBy: "\n")
    }

    func testEveryPlaceIsTypedOverAndTheCaretReturns() throws {
        for delay in [0, 3] {
            // Two paragraphs above the last word move it by two against the value.
            let end = self.paragraphs.joined().utf16.count - 5
            let editor = RichEditor(self.paragraphs, caret: end)
            editor.delay = delay
            let plan = try self.plan(editor)
            XCTAssertEqual(plan.ranges.count, 4)
            XCTAssertEqual(plan.typeOnce(before: editor.selection, field: editor.field()), .sent)
            XCTAssertEqual(editor.paragraphs, ["Работу делал Codex, а Codex молчал.", "Ещё Codex.", "Именно как Codex работал, конец"])
            XCTAssertEqual(editor.value, plan.text)
            XCTAssertEqual(editor.selection, NSRange(location: end - 4, length: 0))
            XCTAssertEqual(editor.typed, Array(repeating: "Codex", count: 4))
        }
    }

    func testTheCaretBetweenTwoPlacesMovesOnlyWithThoseBeforeIt() throws {
        let editor = RichEditor(self.paragraphs, caret: 21)
        XCTAssertEqual(try self.plan(editor).typeOnce(before: editor.selection, field: editor.field()), .sent)
        XCTAssertEqual(editor.selection, NSRange(location: 20, length: 0))
    }

    func testAWordBeforeALineBreakIsLeftSoThatParagraphsAreNotJoined() throws {
        let editor = RichEditor(["кодекс и кодекс", "кодекс", "кодекс и кодекс"], caret: 8)
        let outcome = try self.plan(editor).typeOnce(before: editor.selection, field: editor.field())
        let expected = ["Codex и кодекс", "кодекс", "Codex и Codex"]
        XCTAssertEqual(editor.paragraphs, expected)
        XCTAssertEqual(try self.written(outcome), expected)
        XCTAssertEqual(editor.selection, NSRange(location: 7, length: 0))
        let only = RichEditor(["и кодекс", "конец"], caret: 0)
        XCTAssertEqual(try self.plan(only).typeOnce(before: only.selection, field: only.field()), .refused)
        XCTAssertEqual(only.selections, [])
    }

    func testAPhraseAndASurrogatePairBesideTheWord() throws {
        let editor = RichEditor(["Начало 👩‍💻", "👩‍💻клод код👍🏽 и клод код"], caret: 0)
        XCTAssertEqual(try self.plan(editor, heard: "клод код", fixed: "Claude Code").typeOnce(before: editor.selection, field: editor.field()), .sent)
        XCTAssertEqual(editor.paragraphs, ["Начало 👩‍💻", "👩‍💻Claude Code👍🏽 и Claude Code"])
    }

    func testAKeyPressedDuringTheSelectionReturnsTheCaretAndTypesNothing() throws {
        // With a delay the field still reports the old caret, although the word is about to be selected.
        for delay in [0, 1, 5] {
            let editor = RichEditor(self.paragraphs, caret: 3)
            editor.delay = delay
            var isIdle = true
            editor.onSelect = { _ in isIdle = false }
            XCTAssertEqual(try self.plan(editor).typeOnce(before: editor.selection, field: editor.field(canWrite: { isIdle })), .unsent)
            XCTAssertEqual(editor.typed, [])
            XCTAssertEqual(editor.selection, NSRange(location: 3, length: 0), "delay \(delay)")
            XCTAssertEqual(editor.paragraphs, self.paragraphs)
        }
    }

    func testAKeyPressedAfterAWordStillFindsTheCaretInItsPlace() throws {
        for (text, isWhole) in [(["кодекс и конец"], true), (["кодекс и кодекс"], false)] {
            let editor = RichEditor(text, caret: 8)
            var isIdle = true
            editor.onType = { _ in isIdle = false }
            let plan = try self.plan(editor), outcome = plan.typeOnce(before: editor.selection, field: editor.field(canWrite: { isIdle }))
            XCTAssertEqual(editor.typed, ["Codex"])
            XCTAssertEqual(editor.selection, NSRange(location: isWhole ? 7 : 8, length: 0))
            if isWhole { XCTAssertEqual(outcome, .sent) } else { XCTAssertEqual(try self.written(outcome), ["кодекс и Codex"]) }
        }
    }

    func testASlowProgramEndsTheWriteAndKeepsWhatIsDone() throws {
        let editor = RichEditor(self.paragraphs, caret: 3)
        editor.onType = { editor in if editor.typed.count == 2 { editor.seconds = 60 } }
        let outcome = try self.plan(editor).typeOnce(before: editor.selection, field: editor.field())
        XCTAssertEqual(try self.written(outcome).last, "Именно как Codex работал, конец")
        XCTAssertEqual(editor.selection.length, 0)
        XCTAssertLessThanOrEqual(editor.typed.count, 2)
        let frozen = RichEditor(self.paragraphs, caret: 3)
        frozen.seconds = 60
        XCTAssertEqual(try self.plan(frozen).typeOnce(before: frozen.selection, field: frozen.field()), .refused)
        XCTAssertEqual(frozen.selections, [])
    }

    func testAProgramThatStopsAnsweringGetsItsCaretBack() throws {
        let editor = RichEditor(self.paragraphs, caret: 3)
        let usual = editor.field(pause: { editor.seconds += 0.5 })
        var isAnswering = true
        editor.onSelect = { _ in isAnswering = false }
        let field = DictionaryCorrectionRichField(
            read: { isAnswering ? editor.snapshot() : .init(value: nil, selection: nil, focused: false, isAnswered: false) },
            string: usual.string,
            selected: usual.selected,
            select: usual.select,
            type: usual.type,
            pause: usual.pause,
            elapsed: usual.elapsed
        )
        XCTAssertEqual(try self.plan(editor).typeOnce(before: editor.selection, field: field), .refused)
        XCTAssertEqual(editor.selection, NSRange(location: 3, length: 0))
        XCTAssertEqual(editor.typed, [])
        XCTAssertLessThan(editor.seconds, 5)
    }

    func testAKeyThatErasedTheSelectedWordStopsTheWriteWithoutMovingTheNewCaret() throws {
        let editor = RichEditor(self.paragraphs, caret: 3)
        editor.onSelect = { editor in
            editor.onSelect = nil
            editor.insert("я")
        }
        XCTAssertEqual(try self.plan(editor).typeOnce(before: editor.selection, field: editor.field()), .unsent)
        XCTAssertEqual(editor.typed, [])
        XCTAssertEqual(editor.paragraphs.last, "Именно как я работал, конец")
        XCTAssertEqual(editor.selections.count, 1)
    }

    func testTheNextWordIsLeftWhenThePersonGoesOnTyping() throws {
        let editor = RichEditor(self.paragraphs, caret: 3)
        editor.onType = { $0.insert("!") }
        let outcome = try self.plan(editor).typeOnce(before: editor.selection, field: editor.field())
        XCTAssertEqual(try self.written(outcome), Array(self.paragraphs.dropLast()) + ["Именно как Codex работал, конец"])
        XCTAssertEqual(editor.typed, ["Codex"])
        XCTAssertEqual(editor.paragraphs.last, "Именно как Codex! работал, конец")
        XCTAssertEqual(editor.selections.count, 1, "The caret belongs to the person")
    }

    func testAMovedCaretAfterOnePlaceKeepsTheOthers() throws {
        let editor = RichEditor(self.paragraphs, caret: 3)
        editor.onType = { $0.selection = .init(location: 1, length: 0) }
        let outcome = try self.plan(editor).typeOnce(before: editor.selection, field: editor.field())
        XCTAssertEqual(try self.written(outcome), editor.paragraphs)
        XCTAssertEqual(editor.typed, ["Codex"])
        XCTAssertEqual(editor.selection, NSRange(location: 1, length: 0))
    }

    func testAnEditorThatIgnoresSelectionOrTypingIsRefusedOnce() throws {
        let deaf = RichEditor(self.paragraphs, caret: 3)
        deaf.ignoresSelection = true
        XCTAssertEqual(try self.plan(deaf).typeOnce(before: deaf.selection, field: deaf.field()), .refused)
        XCTAssertEqual(deaf.typed, [])
        let mute = RichEditor(self.paragraphs, caret: 3)
        mute.ignoresTyping = true
        XCTAssertEqual(try self.plan(mute).typeOnce(before: mute.selection, field: mute.field()), .refused)
        XCTAssertEqual(mute.typed, ["Codex"])
        XCTAssertEqual(mute.selection, NSRange(location: 3, length: 0), "The word must not stay selected")
        XCTAssertEqual(mute.paragraphs, self.paragraphs)
    }

    func testAnUncertainPlaceIsNeverTouched() throws {
        // Both lines read the same one break apart, so nobody can tell which place the offset means.
        let editor = RichEditor(["a", "ммммммм", "м"], caret: 0)
        let value = editor.value
        let place = NSRange(location: 4, length: 2), changed = (value as NSString).replacingCharacters(in: place, with: "ok")
        let plan = DictionaryCorrectionReplacementPlan(source: value, ranges: [place], replacements: ["ok"], text: changed)
        let usual = editor.field()
        let field = DictionaryCorrectionRichField(
            read: editor.snapshot,
            string: { range in
                range.location >= 0 ? (value as NSString).substring(with: .init(location: 2, length: min(range.length, 7))) : nil
            },
            selected: usual.selected,
            select: usual.select,
            type: usual.type
        )
        XCTAssertEqual(plan.typeOnce(before: editor.selection, field: field), .refused)
        XCTAssertEqual(editor.selections, [])
        XCTAssertEqual(editor.typed, [])
    }

    func testSignsThatOpenAMenuAndChangedOrUnfocusedFieldsAreLeftAlone() throws {
        let editor = RichEditor(self.paragraphs, caret: 3)
        XCTAssertEqual(try self.plan(editor, fixed: "/codex").typeOnce(before: editor.selection, field: editor.field()), .refused)
        let plan = try self.plan(editor)
        XCTAssertEqual(plan.typeOnce(before: .init(location: 9, length: 0), field: editor.field()), .unsent)
        editor.isFocused = false
        XCTAssertEqual(plan.typeOnce(before: editor.selection, field: editor.field()), .unsent)
        XCTAssertEqual(editor.selections, [])
        XCTAssertEqual(editor.typed, [])
    }

    func testAProgramThatHasQuitTakesNothingAndIsNotMistakenForAnotherKindOfField() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try process.run()
        process.waitUntilExit()
        let pid = process.processIdentifier, element = AXUIElementCreateApplication(pid)
        // An unanswered question must not pass for a native field, which takes a whole new text.
        XCTAssertEqual(AutomaticDictionaryCorrectionTracker.webField(element), .unknown)
        var mayWrite = false
        let editor = RichEditor(self.paragraphs, caret: 3)
        let field = DictionaryCorrectionRichField(element: element, pid: pid, canWrite: { mayWrite }, read: editor.snapshot)
        XCTAssertFalse(field.canWrite())
        XCTAssertNil(field.string(.init(location: 0, length: 1)))
        XCTAssertNil(field.selected())
        XCTAssertFalse(field.select(.init(location: 0, length: 1)))
        let start = field.elapsed()
        field.pause()
        XCTAssertGreaterThan(field.elapsed(), start)
        mayWrite = true
        XCTAssertEqual(try self.plan(editor).typeOnce(before: editor.selection, field: field), .refused)
        XCTAssertEqual(editor.paragraphs, self.paragraphs)
        // Nobody receives the key event of a program that is gone, and none is made without one.
        XCTAssertTrue(field.type("Codex"))
        XCTAssertFalse(DictionaryCorrectionRichField(element: element, pid: 0, canWrite: { true }, read: editor.snapshot).type("Codex"))
    }

    func testUndoReturnsTheDictatedWordsInTheSameWay() throws {
        let editor = RichEditor(["Codex и Codex.", "ещё Codex"], caret: 23)
        let value = editor.value
        let places = [NSRange(location: 8, length: 5), NSRange(location: 19, length: 5)].map {
            DictionaryCorrectionPlace(range: $0, written: "Codex", dictated: "кодекс")
        }
        let isComplete = DictionaryCorrectionReplacementPlan.undoLeft(places, value: value, hasExactCaret: false, read: editor.snapshot, write: { plan, before, _ in
            plan.typeOnce(before: before, field: editor.field())
        })
        XCTAssertEqual(isComplete, true)
        XCTAssertEqual(editor.paragraphs, ["Codex и кодекс.", "ещё кодекс"])
        XCTAssertEqual(editor.selection, NSRange(location: 25, length: 0))
    }
}
#endif
