@testable import FluidVoice_Debug
import Foundation
import XCTest

#if DEBUG
/// A formatted editor of a Chromium program: its offsets leave out line breaks of the value it reports.
private final class RichEditor {
    /// The text at the editor's own offsets, and where each paragraph ends in it.
    var paragraphs: [String]
    var selection: NSRange
    var typed: [String] = []
    var selections: [NSRange] = []
    var ignoresTyping = false, ignoresSelection = false, isFocused = true
    /// Reads that still show the state from before the last action.
    var delay = 0
    private var late: [DictionaryCorrectionSnapshot] = []
    var onSelect: ((RichEditor) -> Void)?
    var onType: ((RichEditor) -> Void)?

    init(_ paragraphs: [String], caret: Int) {
        self.paragraphs = paragraphs
        self.selection = .init(location: caret, length: 0)
    }

    var flat: String { self.paragraphs.joined() }
    var value: String { self.paragraphs.joined(separator: "\n") }
    private var now: DictionaryCorrectionSnapshot { .init(value: self.value, selection: self.selection, focused: self.isFocused) }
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
                break
            }
            start += length
        }
        self.selection = .init(location: self.selection.location + text.utf16.count, length: 0)
    }

    func field(canWrite: @escaping () -> Bool = { true }) -> DictionaryCorrectionRichField {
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
            }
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

    func testAPhraseAndASurrogatePairBesideTheWord() throws {
        let editor = RichEditor(["Начало 👩‍💻", "👩‍💻клод код👍🏽 и клод код"], caret: 0)
        XCTAssertEqual(try self.plan(editor, heard: "клод код", fixed: "Claude Code").typeOnce(before: editor.selection, field: editor.field()), .sent)
        XCTAssertEqual(editor.paragraphs, ["Начало 👩‍💻", "👩‍💻Claude Code👍🏽 и Claude Code"])
    }

    func testAKeyPressedDuringTheSelectionReturnsTheCaretAndTypesNothing() throws {
        let editor = RichEditor(self.paragraphs, caret: 3)
        var isIdle = true
        editor.onSelect = { _ in isIdle = false }
        XCTAssertEqual(try self.plan(editor).typeOnce(before: editor.selection, field: editor.field(canWrite: { isIdle })), .unsent)
        XCTAssertEqual(editor.typed, [])
        XCTAssertEqual(editor.selection, NSRange(location: 3, length: 0))
        XCTAssertEqual(editor.paragraphs, self.paragraphs)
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
        XCTAssertEqual(try self.plan(editor).typeOnce(before: editor.selection, field: editor.field()), .refused)
        XCTAssertEqual(editor.typed, ["Codex"])
        XCTAssertEqual(editor.paragraphs.last, "Именно как Codex! работал, конец")
        XCTAssertEqual(editor.selections.count, 1, "The caret belongs to the person")
    }

    func testAMovedCaretAfterOnePlaceKeepsTheOthers() throws {
        let editor = RichEditor(self.paragraphs, caret: 3)
        editor.onType = { $0.selection = .init(location: 1, length: 0) }
        XCTAssertEqual(try self.plan(editor).typeOnce(before: editor.selection, field: editor.field()), .sent)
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

    func testUndoReturnsTheDictatedWordsInTheSameWay() throws {
        let editor = RichEditor(["Codex и Codex", "ещё Codex"], caret: 22)
        let value = editor.value
        let places = [NSRange(location: 8, length: 5), NSRange(location: 18, length: 5)].map {
            DictionaryCorrectionPlace(range: $0, written: "Codex", dictated: "кодекс")
        }
        let isComplete = DictionaryCorrectionReplacementPlan.undoLeft(places, value: value, hasExactCaret: false, read: editor.snapshot, write: { plan, before, _ in
            plan.typeOnce(before: before, field: editor.field())
        })
        XCTAssertEqual(isComplete, true)
        XCTAssertEqual(editor.paragraphs, ["Codex и кодекс", "ещё кодекс"])
        XCTAssertEqual(editor.selection, NSRange(location: 24, length: 0))
    }
}
#endif
