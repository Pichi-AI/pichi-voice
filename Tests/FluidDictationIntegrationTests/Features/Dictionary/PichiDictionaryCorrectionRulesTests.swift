@testable import FluidVoice_Debug
import Foundation
import XCTest

@MainActor
final class PichiDictionaryCorrectionRulesTests: XCTestCase {
    private func detect(_ before: String, _ after: String, isTypedOn: Bool = false) -> AutomaticDictionaryCorrectionCandidate? {
        AutomaticDictionaryCorrectionDetector.candidate(before: before,
            after: after,
            insertedRange: NSRange(location: 0, length: before.utf16.count),
            allowsInsertionAtEnd: true,
            isTypedOn: isTypedOn)
    }

    func testNamesAndPhrases() {
        for (heard, fixed) in [("пи чи", "Pichi"), ("Pichi", "пи чи"), ("чат джи пи ти", "ChatGPT"),
                              ("пиччи", "Pichi Voice"), ("пиччи войс", "Pichi"), ("нод", "Node.js"),
                              ("си", "C++"), ("си", "C#"), ("рд", "R&D"), ("пичи", "pichi.ai"),
                              ("C++", "C#"), ("орбид деск", "Орбит Деск"), ("Клауд", "Claude"),
                              ("pichi ai", "pichi.ai"), ("Nodejs", "Node.js"),
                              ("Dflash", "DFlash"), ("Йозеф", "Йозефф")] {
            let before = "😀 [\(heard)]!"
            let found = self.detect(before, "😀 [\(fixed)]!")
            XCTAssertEqual(found?.heardText, heard, before)
            XCTAssertEqual(found?.correctedText, fixed, before)
            XCTAssertEqual(found?.sourceUTF16Range, (before as NSString).range(of: heard), before)
        }
    }

    func testNonCorrections() {
        for (heard, fixed) in [("машина", "машины"), ("письмо", "письма"), ("книга", "книгой"),
                              ("кот", "коты"), ("cat", "cats"), ("walk", "walked"),
                              ("сегодня", "завтра"), ("поменять всё", "я решил уйти"),
                              ("тест", "тест!"), ("тест", "тест."), ("тест", "тест "),
                              ("тест", ""), ("два слова", "слова"), ("привет", "привет всем"),
                              ("Orbit", "Orbit Desk"), ("orbit", "Orbit Desk"), ("Orbit Pro", "Orbit Desk Pro"),
                              ("Orbit Desk", "Orbit"), ("2", "3"), ("v2", "v3"), ("2026 год", "2027 год"),
                              // Punctuation is no spelling, and a dot that goes away is no name.
                              ("те", "т.е."), ("из за", "из-за"), ("e mail", "e-mail"), ("pichi.ai", "pichi ai"),
                              ("word", "a\nparagraph"), ("hello", "http://example.com"), ("a", "b")] {
            XCTAssertNil(self.detect(heard, fixed), "\(heard) -> \(fixed)")
            XCTAssertNil(self.detect(heard, fixed, isTypedOn: true), "typed: \(heard) -> \(fixed)")
        }
    }

    func testAnotherEndingIsNotACorrection() {
        // Also of names and loanwords that no lexicon knows.
        for (heard, fixed) in [("джира", "джиру"), ("Зорбина", "Зорбину"), ("коммит", "коммиты"), ("задеплоить", "задеплоил"),
                              ("Зорбина Войс", "Зорбину Войс")] {
            XCTAssertNil(self.detect(heard, fixed), "\(heard) -> \(fixed)")
            XCTAssertNil(self.detect(fixed, heard), "\(fixed) -> \(heard)")
        }
        for (heard, fixed) in [("Квантела", "Квантелла"), ("Зарбина", "Зорбина"), ("Зарбина", "Зорбину")] {
            XCTAssertEqual(self.detect(heard, fixed)?.correctedText, fixed)
        }
    }

    func testAPhraseMayChangeItsAlphabetOnlyWhenItSoundsTheSame() {
        for (heard, fixed) in [("клод код", "Claude Code"), ("пичи войс", "Pichi Voice"), ("C plus plus", "C++"), ("C sharp", "C#"), ("R and D", "R&D")] {
            XCTAssertEqual(self.detect(heard, fixed)?.correctedText, fixed)
        }
        XCTAssertNil(self.detect("новый день", "Orbit Desk"))
    }

    func testTextTypedAfterANameIsNoPartOfIt() {
        for (typed, heard, name) in [("Zorbina and then we go", "Zarbina", "Zorbina"), ("Pichi Voice", "пиччи", "Pichi Voice"),
                                     ("Node.js JS", "Node JS", "Node.js JS"), ("Pichi и потом", "пиччи", "Pichi"), ("Orbit", "Orbidesk", "Orbit")] {
            XCTAssertEqual(DictionarySoundalike.name(in: typed, heard: heard), name)
        }
        typealias Detector = AutomaticDictionaryCorrectionDetector
        XCTAssertFalse(Detector.isNameFinished(before: "Open Zarbina", after: "Open Zorbina", endingAt: 12))
        XCTAssertTrue(Detector.isNameFinished(before: "Open Zarbina", after: "Open Zorbina and ", endingAt: 17))
    }

    func testTheSameLettersInARowBelongToThePlaceOfTheCaret() throws {
        typealias Detector = AutomaticDictionaryCorrectionDetector
        let before = "Node JS and Node JS", after = "Node and Node JS"
        XCTAssertEqual(Detector.textChange(before: before, after: after)?.oldRange, .init(location: 5, length: 3))
        XCTAssertEqual(Detector.textChange(before: before, after: after, endingAt: 4)?.oldRange, .init(location: 4, length: 3))
        XCTAssertEqual(Detector.textChange(before: "aa", after: "aaa", endingAt: 1)?.newRange, .init(location: 0, length: 1))
        // A caret elsewhere proves nothing.
        XCTAssertEqual(Detector.textChange(before: before, after: after, endingAt: 0)?.oldRange, .init(location: 5, length: 3))
    }

    func testTypingGoesOverTheSelectionOrToTheLastCaret() {
        typealias Row = (before: String, after: String, last: NSRange?, now: NSRange?, isEvent: Bool, old: NSRange?, new: NSRange?, selected: NSRange?)
        func range(_ location: Int, _ length: Int = 0) -> NSRange { .init(location: location, length: length) }
        let rows: [Row] = [
            // The first letter of the name is the first letter of the phrase. Only the selection shows what it replaces.
            ("Use C sharp and C sharp", "Use C and C sharp", range(4, 7), nil, false, range(4, 7), range(4, 1), range(4, 7)),
            ("Use C sharp and C sharp", "Use C and C sharp", range(4, 7), range(5), false, range(4, 7), range(4, 1), range(4, 7)),
            // Nobody has read the selection. The end of a word is gone, not the start of the next one.
            ("Use C sharp and C sharp", "Use C and C sharp", range(23), nil, false, range(5, 6), range(5), nil),
            ("Open the big now", "Open the big Z now", range(12), nil, false, range(12), range(12, 2), nil),
            // A paste can bring the same letters again.
            ("Open Orbit", "Open Orbit", range(5, 5), range(10), true, nil, nil, range(5, 5)),
            ("Open Orbit", "Open Orbit", range(5, 5), range(10), false, nil, nil, nil),
            // Something else has changed than the selection.
            ("Use Orbit", "Orbit", range(4, 5), nil, false, range(0, 4), range(0), nil),
            ("Open Orbit now", "Open Orbi now", range(5, 5), range(12), false, range(9, 1), range(9), nil),
            ("Open Orbit", "Open Orbits", nil, range(11), false, range(10), range(10, 1), nil)
        ]
        for row in rows {
            let edit = DictionaryCorrectionTiming.edit(from: row.before, to: row.after, at: row.last, endingAt: row.now,
                within: range(0, row.before.utf16.count), isEvent: row.isEvent)
            XCTAssertEqual(edit.change?.oldRange, row.old, row.after)
            XCTAssertEqual(edit.change?.newRange, row.new, row.after)
            XCTAssertEqual(edit.selected, row.selected, row.after)
        }
        // Outside of the dictation nothing is known about the selection.
        let outside = DictionaryCorrectionTiming.edit(from: "Use C sharp and", to: "Use C and", at: range(4, 7), endingAt: nil, within: range(12, 3), isEvent: false)
        XCTAssertEqual(outside.change?.oldRange, range(5, 6))
        XCTAssertNil(outside.selected)
    }

    func testEveryKeyIsCountedOnceWhenItsLetterIsShown() {
        func change(_ old: (Int, Int), _ new: (Int, Int)) -> AutomaticDictionaryTextChange {
            .init(oldRange: .init(location: old.0, length: old.1), newRange: .init(location: new.0, length: new.1))
        }
        func caret(_ location: Int, _ length: Int = 0) -> NSRange { .init(location: location, length: length) }
        var field = DictionaryCorrectionField(keys: 10)
        // One key replaces a whole selection, and one held key deletes several letters.
        field.count(change((5, 7), (5, 1)), from: caret(5, 7), to: caret(6), pressed: 13, began: 11, isRested: false)
        XCTAssertEqual(field.keys, 11)
        field.count(change((8, 4), (8, 0)), from: caret(12), to: caret(8), pressed: 13, began: 13, isRested: false)
        XCTAssertEqual(field.keys, 12)
        // Letters that are not shown yet stay unexplained, and never more is explained than was pressed.
        field = .init(keys: 10)
        field.count(change((6, 0), (6, 2)), from: caret(6), to: caret(8), pressed: 15, began: 13, isRested: false)
        XCTAssertEqual(field.keys, 12)
        field.count(change((8, 0), (8, 9)), from: caret(8), to: caret(17), pressed: 15, began: 15, isRested: false)
        XCTAssertEqual(field.keys, 15)
        // The caret has run ahead of three letters. They come with the next read and count once.
        field = .init(keys: 10)
        field.count(nil, from: caret(6), to: caret(9), pressed: 13, began: 13, isRested: false)
        XCTAssertEqual(field.keys, 10)
        field.count(change((6, 0), (6, 3)), from: caret(9), to: caret(9), pressed: 13, began: 13, isRested: false)
        XCTAssertEqual(field.keys, 13)
        // Three steps with the arrow keys, confirmed by the same read again or by a letter typed there.
        field = .init(keys: 10)
        field.count(nil, from: caret(6), to: caret(9), pressed: 13, began: 13, isRested: false)
        field.count(nil, from: caret(9), to: caret(9), pressed: 13, began: 13, isRested: false)
        XCTAssertEqual(field.keys, 13)
        field = .init(keys: 10)
        field.count(nil, from: caret(6), to: caret(9), pressed: 13, began: 13, isRested: false)
        field.count(change((9, 0), (9, 1)), from: caret(9), to: caret(10), pressed: 14, began: 14, isRested: false)
        XCTAssertEqual(field.keys, 14)
        // After a rest, and with a visible selection, nothing is on its way. Later keys are.
        field = .init(keys: 10)
        field.count(nil, from: caret(6), to: caret(6), pressed: 15, began: 13, isRested: true)
        XCTAssertEqual(field.keys, 13)
        field.count(nil, from: caret(6), to: caret(5, 7), pressed: 16, began: nil, isRested: false)
        XCTAssertEqual(field.keys, 16)
    }

    func testOneReadWithSeveralWordsIsTakenApart() throws {
        let candidate = NSRange(location: 5, length: 2)
        func parts(_ added: String) throws -> [String] {
            let text = "Open Zo" + added
            let change = AutomaticDictionaryTextChange(oldRange: .init(location: 7, length: 0), newRange: .init(location: 7, length: added.utf16.count))
            guard let (word, rest) = DictionaryCorrectionTiming.separate(change, in: text, candidate: candidate) else { return [] }
            return [word, rest].map { (text as NSString).substring(with: $0.newRange) }
        }
        XCTAssertEqual(try parts("na. Next"), ["na", ". Next"])
        XCTAssertEqual(try parts("na and"), ["na", " and"])
        XCTAssertEqual(try parts("de.js, then"), ["de.js", ", then"])
        XCTAssertEqual(try parts("R&D now"), ["R&D", " now"])
        XCTAssertEqual(try parts("de.js"), [])
        XCTAssertEqual(try parts(" now"), [])
        // After a dot a new sentence begins. It is no part of the name.
        let space = AutomaticDictionaryTextChange(oldRange: .init(location: 7, length: 0), newRange: .init(location: 7, length: 1))
        XCTAssertTrue(DictionaryCorrectionTiming.joinsPhrase(space, in: "Open Zo ", candidate: candidate))
        XCTAssertFalse(DictionaryCorrectionTiming.joinsPhrase(space, in: "Open Z. ", candidate: candidate))
    }

    func testAProgramThatHasQuitIsNotABusyOne() throws {
        let program = Process()
        program.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try program.run()
        program.waitUntilExit()
        XCTAssertTrue(PasteVerifier.hasQuit(program.processIdentifier))
        XCTAssertFalse(PasteVerifier.hasQuit(getpid()))
        XCTAssertGreaterThanOrEqual(PasteVerifier.keysPressed(), 0)
    }

    func testAChangedMeaningIsTheWishOfOnePlace() async {
        await DictionaryAudioLearningService.prepareSpellingLookup()
        for (heard, fixed, startsSentence, expected) in [
            ("Monday", "Tuesday", false, true), ("files", "documents", false, true),
            // Another person is another meaning too. "Маша" and "Даша" sound alike: the first may have been misheard.
            ("John", "Mary", false, true), ("Маше", "Пете", false, DictionaryKnownWords.tellsRussianNames), ("Маша", "Даша", false, false),
            // Only a name is written with a capital letter in the middle of a sentence.
            ("soon", "Zoom", false, false), ("soon", "Zoom", true, true),
            ("home", "Hume", true, false), ("Orbidesk", "documents", false, false)
        ] {
            XCTAssertEqual(DictionaryKnownWords.changesMeaning(heard, fixed, startsSentence: startsSentence), expected, "\(heard) -> \(fixed)")
        }
    }

    func testSearchNeverStartsOrEndsInsideACharacter() throws {
        let text = "क्योम Alfa योम. योम और क्योम."
        let range = (text as NSString).range(of: "योम", options: .literal, range: NSRange(location: 6, length: text.utf16.count - 6))
        let plan = try XCTUnwrap(DictionaryCorrectionReplacementPlan(sourceText: text, range: range, replacement: "योन"))
        XCTAssertEqual(plan.text, "क्योम Alfa योन. योन और क्योम.")
        XCTAssertEqual(plan.ranges.count, 2)
        let accented = "Cafe\u{301} Cafe"
        XCTAssertEqual(DictionaryCorrectionReplacementPlan.exactTermRanges(of: "Cafe",
            in: accented,
            scope: NSRange(location: 0, length: accented.utf16.count)), [.init(location: 6, length: 4)])
    }

    func testDeletingDictatedLettersProtectsTheResultButUndoingAnInsertionDoesNot() {
        for (before, removed) in [("Or-bit", "-"), ("Or bit", " "), ("Orbits", "s"), ("XOrbit", "X"), ("Orxbit", "x")] {
            var map = DictionaryCorrectionTextMap(originalText: before)
            XCTAssertTrue(map.replace(range: (before as NSString).range(of: removed), replacement: "", isTyped: true))
            XCTAssertTrue(map.hasTyped("Orbit", outside: "Orbis"), before)
        }
        var map = DictionaryCorrectionTextMap(originalText: "Orbit now")
        XCTAssertTrue(map.replace(range: .init(location: 2, length: 0), replacement: "x", isTyped: true))
        XCTAssertTrue(map.replace(range: .init(location: 2, length: 1), replacement: "", isTyped: true))
        XCTAssertTrue(map.replace(range: .init(location: 5, length: 4), replacement: "", isTyped: true))
        XCTAssertFalse(map.hasTyped("Orbit", outside: "Orbis"))
    }

    func testSplitAndShortenedPhrasesProtectTheirRemainingWords() {
        var split = DictionaryCorrectionTextMap(originalText: "datacloud")
        XCTAssertTrue(split.replace(range: .init(location: 4, length: 0), replacement: " ", isTyped: true))
        XCTAssertTrue(split.hasTyped("cloud", outside: "Claude"))
        var cut = DictionaryCorrectionTextMap(originalText: "Orbit Desk.")
        for offset in (5...9).reversed() {
            XCTAssertTrue(cut.replace(range: .init(location: offset, length: 1), replacement: "", isTyped: true))
        }
        XCTAssertTrue(cut.hasTyped("Orbit", outside: "Orbis"))
    }

    func testRevisingOneWordRequiresTheCompleteApprovedPhraseAtItsOwnOrigin() throws {
        let text = "😀 Orbidesk and Orbit Dsek"
        var map = DictionaryCorrectionTextMap(originalText: text)
        let origin = (text as NSString).range(of: "Orbidesk")
        XCTAssertTrue(map.replace(range: origin, replacement: "Orbit Dsek", isTyped: true))
        let first = (map.text as NSString).range(of: "Dsek")
        let other = (map.text as NSString).range(of: "Dsek", options: .backwards)
        XCTAssertEqual(map.revisedPhrase("Orbit Dsek", original: origin, editing: first, heard: "Dsek", replacement: "Desk"), "Orbit Desk")
        XCTAssertNil(map.revisedPhrase("Orbit Dsek", original: origin, editing: other, heard: "Dsek", replacement: "Desk"))
        XCTAssertNil(map.revisedPhrase("Orbit Dsek", original: origin, editing: first, heard: "sek", replacement: "esk"))
        XCTAssertNil(map.revisedPhrase("Dsek", original: origin, editing: first, heard: "Dsek", replacement: "Desk"))
        XCTAssertTrue(map.replace(range: (map.text as NSString).range(of: "Orbit"), replacement: "Other", isTyped: true))
        XCTAssertNil(map.revisedPhrase("Orbit Dsek", original: origin, editing: first, heard: "Dsek", replacement: "Desk"))
    }

    func testUndoReturnsEveryPlaceThatStillHoldsOurWord() throws {
        let value = "Orbit Orbital ORBIT Orbit"
        let places = [DictionaryCorrectionPlace(range: .init(location: 20, length: 5), written: "Orbit", dictated: "OrBiS"),
                      DictionaryCorrectionPlace(range: .init(location: 6, length: 5), written: "Orbit", dictated: "ORBIS")]
        let undo = DictionaryCorrectionReplacementPlan.undoing(places, in: value)
        XCTAssertEqual(undo.plan?.text, "Orbit Orbital ORBIT OrBiS")
        XCTAssertFalse(undo.isComplete, "Orbital belongs to the person")
        let done = DictionaryCorrectionReplacementPlan.undoing([places[0]], in: "Orbit Orbital ORBIT OrBiS")
        XCTAssertNil(done.plan)
        XCTAssertTrue(done.isComplete)
        let followed = DictionaryCorrectionPlace.follow(places, from: value, to: "New Orbit Orbital ORBIT Orbit")
        XCTAssertEqual(followed.map(\.range.location), [24, 10])
        let edited = "Orbit Orbital ORBIT Orbx"
        let lost = DictionaryCorrectionReplacementPlan.undoing(DictionaryCorrectionPlace.follow([places[0]], from: value, to: edited), in: edited)
        XCTAssertNil(lost.plan)
        XCTAssertFalse(lost.isComplete)
    }

    func testInputDuringSelectionPreventsTheWriteButAllowsACaretRestore() throws {
        let text = "Orbit and Orbis.", caret = NSRange(location: 5, length: 0)
        let scope = NSRange(location: 0, length: text.utf16.count)
        let plan = try XCTUnwrap(DictionaryCorrectionReplacementPlan(sourceText: text,
            range: (text as NSString).range(of: "Orbis"),
            replacement: "Orbit"))
        for moved in [false, true] {
            let other = NSRange(location: 2, length: 0)
            var selection = caret, requests = 0
            XCTAssertEqual(plan.writeOnce(scope: scope,
                before: caret,
                after: caret,
                access: (true, true),
                canWrite: { requests == 0 },
                read: { .init(value: text, selection: selection) },
                select: { range in
                    requests += 1
                    selection = moved ? other : range
                    return true
                },
                send: { _, _ in XCTFail("Key pressed during selection"); return true }), .unsent)
            XCTAssertEqual(selection, moved ? other : caret)
            XCTAssertEqual(requests, moved ? 1 : 2)
        }
    }

    func testAnchors() {
        let anchor = DictionaryCorrectionAnchor.range
        XCTAssertEqual(anchor("пиччи", "😀 пиччи\n", 9), .init(location: 3, length: 5))
        XCTAssertEqual(anchor("пиччи", "пиччи\r\n", 7), .init(location: 0, length: 5))
        XCTAssertEqual(anchor("\"пиччи\"", "«пиччи»", 7), .init(location: 0, length: 7))
        XCTAssertNil(anchor("пиччи", "пиччи X", 7))
        XCTAssertNil(anchor("пиччи", "пиччи", NSNotFound))
        XCTAssertNil(anchor("пиччи", "пиччи", -1))
        XCTAssertNil(anchor("пиччи", "пиччи", 4))
    }

    func testLiveTermBoundariesAndCapitalization() throws {
        let source = "Орбид, орбид. Орбид! (ОРБИД) орбиды суперорбид орбид-тест орбид_а орбид.ai"
        let range = (source as NSString).range(of: "Орбид")
        let plan = try XCTUnwrap(DictionaryCorrectionReplacementPlan(sourceText: source, range: range, replacement: "орбита", matchingCaseVariants: true))
        XCTAssertEqual(plan.text, "Орбита, орбита. Орбита! (Орбита) орбиды суперорбид орбид-тест орбид_а орбид.ai")
        XCTAssertEqual(plan.ranges.count, 4)
        for (name, text) in [("C++", "C++ C++Builder C++# XC++"), ("C#", "C# C#x C##"),
                             ("R&D", "R&D R&Dx fooR&D"), ("Node.js", "Node.js Node.js.org XNode.js")] {
            let matches = DictionaryCorrectionReplacementPlan.exactTermRanges(of: name, in: text, scope: .init(location: 0, length: text.utf16.count), ignoringCase: true)
            XCTAssertEqual(matches, [NSRange(location: 0, length: name.utf16.count)])
        }
    }

    func testCaseInsensitiveRepeatsNeverExtendFinishedText() {
        for (heard, fixed, source, expected) in [
            ("orbit", "Orbit Desk", "Orbit Desk, ORBIT DESK, orbit.", "Orbit Desk, ORBIT DESK, Orbit Desk."),
            ("orbit", "Orbit", "Orbit, ORBIT, orbit.", "Orbit, ORBIT, orbit."),
            ("орбид", "Орбит", "ОРБИД, Орбит, орбид.", "Орбит, Орбит, Орбит.")
        ] {
            var repeats = DictionaryCorrectionRepeats()
            repeats.accept(heard: heard, corrected: fixed, sourceRange: .init(location: 0, length: heard.utf16.count), isRepeated: true)
            let end = NSRange(location: source.utf16.count, length: 0)
            let scope = NSRange(location: 0, length: source.utf16.count)
            let result = repeats.next(in: source, scope: scope, selection: end, protectedRanges: [], map: .init(originalText: source))
            XCTAssertEqual(result?.plan.text ?? source, expected)
            XCTAssertNil(repeats.next(in: source, scope: scope, selection: end, protectedRanges: [], map: .init(originalText: source)), "No retries even on a stale echo")
        }
    }

    func testOneCanonicalEntryWithVariants() throws {
        typealias Worker = DictionaryAudioLearningService
        let entry = SettingsStore.CustomDictionaryEntry(triggers: ["ежык"], replacement: "Ёжик   Про")
        let target = try XCTUnwrap(Worker.correctionTarget(heard: "йожыык", corrected: " ежик про ", entries: [entry]))
        XCTAssertEqual(target.entry.id, entry.id)
        XCTAssertEqual(target.entry.replacement, entry.replacement)
        // Without the Russian language data of macOS a first name looks like any unknown word, and no rule is made of it.
        XCTAssertEqual(target.entry.triggers, DictionaryKnownWords.tellsRussianNames ? ["ежык", "йожыык"] : ["ежык"])
        let duplicate = try XCTUnwrap(Worker.correctionTarget(heard: "  ЁЖЫК ", corrected: "Ежик про", entries: [target.entry]))
        XCTAssertNil(duplicate.addedTrigger)
        XCTAssertEqual(duplicate.entry, target.entry)
        XCTAssertNil(Worker.correctionTarget(heard: "пиччи", corrected: "ежик про", entries: [entry, target.entry]))
        let owned = SettingsStore.CustomDictionaryEntry(triggers: ["пиччи"], replacement: "Another")
        XCTAssertNil(Worker.correctionTarget(heard: "пиччи", corrected: "Pichi", entries: [owned])?.addedTrigger)
        let exact = SettingsStore.CustomDictionaryEntry(triggers: ["ABC"], replacement: "Pichi", caseSensitive: true)
        XCTAssertEqual(Worker.correctionTarget(heard: "пиччи", corrected: "Pichi", entries: [exact])?.entry, exact)
        XCTAssertNotEqual(DictionaryCorrectionEditPolicy.identity("José"), DictionaryCorrectionEditPolicy.identity("Jose"))
    }

    /// Stored pronunciations find their word by this ID, so it must not change between versions.
    func testNewWordIDIsStable() {
        let id = UUID(uuidString: "328EE9EE-6142-8EC0-ACD3-8E6244902AFB")
        XCTAssertEqual(DictionaryAudioLearningService.correctionTarget(label: "Pichi", entries: [])?.id, id)
        XCTAssertEqual(DictionaryAudioLearningService.correctionTarget(label: "PICHI", entries: [])?.id, id)
    }

    func testEnglishAndRussianOrdinarySpeech() async throws {
        await DictionaryAudioLearningService.prepareSpellingLookup()
        let ordinary = ["пить", "печи", "печь", "голос", "тест", "вода", "часы", "кофе", "завтра", "машины",
                        "время", "сегодня", "я", "да", "нет", "книга", "чай", "письмо", "город", "дом",
                        "word", "drink", "cloud", "time", "it", "in", "and", "this", "voice", "project"]
        let entries = try ordinary.map { heard in
            try XCTUnwrap(DictionaryAudioLearningService.correctionTarget(heard: heard, corrected: "Zynoro", entries: [])).entry
        }
        let rules = DictionaryReplacementRule.compile(for: entries)
        var replacements = 0
        for word in ordinary {
            for number in 0..<100 {
                let text = "Фраза \(number). \(word) и \(word.uppercased())!"
                for rule in rules { replacements += rule.regex.numberOfMatches(in: text, range: NSRange(location: 0, length: text.utf16.count)) }
            }
        }
        print("CORRECTION_ORDINARY sentences=3000 occurrences=6000 replacements=\(replacements)")
        XCTAssertEqual(replacements, 0)
        XCTAssertTrue(entries.allSatisfy { $0.triggers.isEmpty })
    }

    func testOnlyAnUnknownWordThatSoundsAlikeBecomesARule() async {
        await DictionaryAudioLearningService.prepareSpellingLookup()
        typealias Worker = DictionaryAudioLearningService
        for (heard, corrected) in [("пиччи", "Pichi"), ("пи чи", "Pichi"), ("Pichhii", "Pichi"), ("питчи", "Pichi"), ("пичьи", "pichi.ai"),
                                   ("чат джи пи ти", "ChatGPT"), ("чятжпт", "ChatGPT"), ("нодаа", "Node.js"), ("сиплюсс", "C++"),
                                   ("сишарпп", "C#"), ("кубернетис", "Kubernetes"), ("эйч ти эм эль", "HTML"), ("клауд", "Claude"),
                                   ("Orbidesk", "Orbit Desk"), ("дедлайн", "Deadline")] {
            XCTAssertTrue(Worker.safeSpelling(heard, for: corrected), "\(heard) -> \(corrected)")
        }
        XCTAssertEqual(Worker.safeSpelling("орбид деск", for: "Орбит Деск"), DictionaryKnownWords.tellsRussianNames)
        // Known words, their forms and names, also when the other word sounds alike.
        for (heard, corrected) in [("files", "documents"), ("files", "Fyles"), ("emails", "Emayls"), ("backend", "Backent"),
                                   ("Маше", "Пете"), ("Маше", "Маще"), ("Маша", "Даша"), ("Monday", "Mondey"), ("John", "Jon"),
                                   ("пить", "Pichi"), ("cloud", "Claude"), ("дедлайн", "deadline")] {
            XCTAssertFalse(Worker.safeSpelling(heard, for: corrected), "\(heard) -> \(corrected)")
        }
        // Unknown words that do not sound alike.
        for (heard, corrected) in [("пиччи", "Zynoro"), ("Orbidesk", "Lumaro"), ("орбид деск", "Pichi")] {
            XCTAssertFalse(Worker.safeSpelling(heard, for: corrected), "\(heard) -> \(corrected)")
        }
    }

    func testKeptVoiceMatchCannotPromoteOrdinaryWords() async throws {
        let word = SettingsStore.CustomDictionaryEntry(triggers: ["пичи"], replacement: "Pichi")
        var saved = [word]
        var writes = 0
        let learner = DictionaryVoiceSpellingLearner(window: .zero,
            isEnabled: { true },
            canWrite: { true },
            load: { saved },
            save: { saved = $0; writes += 1 })
        defer { learner.cancelAll() }
        learner.propose(["пить", "печи!", "voice", "пиччи"].map {
            DictionaryVoiceSpelling(entryID: word.id, label: word.replacement, spelling: $0)
        })
        for _ in 0..<200 where learner.pendingCount > 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(learner.pendingCount, 0)
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(saved.first?.triggers, ["пичи", "пиччи"])
    }
}
