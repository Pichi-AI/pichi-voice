import Combine
import Foundation
@testable import PichiVoiceMobile
import XCTest

/// Correcting words of a saved recording through the app's own services, store and dictionary.
@MainActor
final class MobileTranscriptWordsTests: XCTestCase {
    func testACorrectedWordShowsAtOnceIsSavedRememberedAndTakenBack() async throws {
        let fixture = try await MobileWordFixture("Откройте Пичи сегодня.", "Пичи уже открыт.", for: self), words = fixture.words
        try fixture.correct("Пичи", in: 0, to: " Pichi ")
        XCTAssertEqual(fixture.texts, ["Откройте Pichi сегодня.", "Пичи уже открыт."], "Shown before anything is saved")
        await words.settle()
        XCTAssertEqual(fixture.texts, ["Откройте Pichi сегодня.", "Pichi уже открыт."], "The same mishearing is corrected everywhere")
        XCTAssertEqual(words.notice?.kind, .corrected(places: 2, dictionary: .saved, isHidden: false))
        XCTAssertNil(words.notice?.others)
        XCTAssertEqual(fixture.dictionary.words.map(\.replacement), ["Pichi"])
        let saved = try await fixture.savedTexts()
        XCTAssertEqual(saved, fixture.texts)
        XCTAssertEqual(fixture.accepted, [fixture.texts], "One save for all places")

        words.undoNotice()
        XCTAssertNil(words.notice)
        await words.settle()
        XCTAssertEqual(fixture.texts, fixture.original)
        XCTAssertEqual(fixture.accepted.last, fixture.original, "The page never shows a recording next to its former text")
        XCTAssertTrue(fixture.dictionary.words.isEmpty, "The word is forgotten together with the correction")
        let restored = try await fixture.store.load(id: fixture.session.id)
        XCTAssertEqual(restored?.transcriptSegments, fixture.session.transcriptSegments)
    }

    /// A recording from the time when the model's mark for "ё" was still saved with the words.
    func testARecordingSavedWithAnUnknownLetterReadsAndIsCorrectedLikeAnyOther() async throws {
        let fixture = try await MobileWordFixture("Первая запись.", for: self), words = try await fixture.another("Вот ещ<unk> слово<unk>, да.")
        let paragraph = try XCTUnwrap(words.paragraphs.first), shown = TranscriptWords(paragraph)
        XCTAssertEqual(paragraph.text, "Вот ещё слово, да.")
        XCTAssertTrue(shown.changes.isEmpty, "Nobody corrected a word")
        words.correct("слово", at: (paragraph.text as NSString).range(of: "слово"), of: paragraph.id, to: "дело")
        await words.settle()
        XCTAssertEqual(words.paragraphs.map(\.text), ["Вот ещё дело, да."])
        words.undoLatest()
        await words.settle()
        XCTAssertEqual(words.paragraphs.map(\.text), ["Вот ещё слово, да."])
    }

    func testCorrectingAWordInAManualEditShowsAndRestoresTheLiteralSpelling() async throws {
        let fixture = try await MobileWordFixture("Слово", for: self)
        let session = fixture.session, row = try XCTUnwrap(session.transcriptSegments.first)
        _ = try await fixture.coordinator.editTranscriptText(
            sessionID: session.id, segmentID: row.id, text: "ещ<unk>", expectedRevision: row.revision
        )
        _ = try await fixture.coordinator.correctTranscriptWords(
            sessionID: session.id, edits: [.init(segmentID: row.id, expectedText: "ещ<unk>", text: "ещё")]
        )
        let page = try await fixture.openAgain()
        let paragraph = try XCTUnwrap(page.paragraphs.first)
        XCTAssertEqual(paragraph.text, "ещё")
        XCTAssertEqual(TranscriptWords(paragraph).changes.map(\.heard), ["ещ<unk>"])
        _ = try await fixture.coordinator.undoTranscriptCorrection(sessionID: session.id)
        let restored = try await fixture.openAgain()
        XCTAssertEqual(restored.paragraphs.map(\.text), ["ещ<unk>"])
        _ = try await fixture.coordinator.undoTranscriptCorrection(sessionID: session.id)
        let original = try await fixture.savedTexts()
        XCTAssertEqual(original, fixture.original)
    }

    func testAnOrdinaryWordChangesWhereItWasTappedAndOffersTheOtherPlaces() async throws {
        try await self.verifyOrdinaryWord(recognizesName: false)
    }

    func testAnOrdinaryWordStillOffersOtherPlacesWhenTheCheckerRecognizesTheName() async throws {
        try await self.verifyOrdinaryWord(recognizesName: true)
    }

    private func verifyOrdinaryWord(recognizesName: Bool) async throws {
        // UITextChecker can know the name on one device and reject it on another.
        // Russian "печи" still goes through the real Russian lexicon in both cases.
        let fixture = try await MobileWordFixture(
            paragraphs: ["Откройте печи сегодня.", "Печи и ещё раз печи."],
            checkSpelling: { _, _ in recognizesName },
            for: self
        )
        let words = fixture.words
        try fixture.correct("печи", in: 0, to: "Pichi")
        await words.settle()
        XCTAssertEqual(fixture.texts, ["Откройте Pichi сегодня.", "Печи и ещё раз печи."])
        let outcome: MobileWordDictionary.Outcome = recognizesName ? .ordinary : .savedWithout(heard: "печи")
        XCTAssertEqual(words.notice?.kind, .corrected(places: 1, dictionary: outcome, isHidden: false))
        XCTAssertEqual(fixture.dictionary.words.map(\.replacement), recognizesName ? [] : ["Pichi"])
        XCTAssertEqual(fixture.dictionary.words.map(\.triggers), recognizesName ? [] : [[]])
        XCTAssertEqual(words.notice?.others?.count, 2)
        words.correctOthers()
        await words.settle()
        XCTAssertEqual(fixture.texts, ["Откройте Pichi сегодня.", "Pichi и ещё раз Pichi."])
        XCTAssertEqual(words.notice?.kind, .corrected(places: 2, dictionary: nil, isHidden: false))

        // The menu command takes back one step at a time, whatever the line speaks of.
        words.undoLatest()
        await words.settle()
        XCTAssertEqual(fixture.texts, ["Откройте Pichi сегодня.", "Печи и ещё раз печи."])
        words.undoLatest()
        await words.settle()
        XCTAssertEqual(fixture.texts, fixture.original)
        XCTAssertTrue(fixture.dictionary.words.isEmpty)
        words.undoLatest()
        await words.settle()
        XCTAssertNil(words.notice, "Nothing is left to take back")
    }

    func testACapitalOfASentenceStaysInItsPlace() async throws {
        let fixture = try await MobileWordFixture("Печи горят на столе.", "Задуйте печи. Печи опасны.", for: self), words = fixture.words
        try fixture.correct("Печи", in: 0, to: "Свечи")
        await words.settle()
        XCTAssertEqual(words.notice?.others?.count, 2)
        words.correctOthers()
        await words.settle()
        XCTAssertEqual(fixture.texts, ["Свечи горят на столе.", "Задуйте свечи. Свечи опасны."])
    }

    /// The dose belongs to its place, the name to the dictionary.
    func testADoseTypedWithAMedicineIsNotCarriedElsewhere() async throws {
        let fixture = try await MobileWordFixture("Принимает ксорелто.", "Вечером ксорелто снова.", for: self), words = fixture.words
        try fixture.correct("ксорелто", in: 0, to: "Ксарелто 20 мг")
        await words.settle()
        XCTAssertEqual(fixture.texts, ["Принимает Ксарелто 20 мг.", "Вечером Ксарелто снова."])
        XCTAssertEqual(fixture.dictionary.words.map(\.replacement), ["Ксарелто"])
        XCTAssertEqual(words.notice?.list?.id, "medicine", "The dictionary that is off knows the name")
        words.undoNotice()
        await words.settle()
        XCTAssertEqual(fixture.texts, fixture.original)
        XCTAssertTrue(fixture.dictionary.words.isEmpty)
    }

    /// The wrong medicine was typed together with its dose, and the app wrote it alone in the other place.
    func testASlipTypedWithADoseLeavesNoTrace() async throws {
        for redactor in [nil, MobileWordRedactor(secret: "Иванов")] {
            let fixture = try await MobileWordFixture("Принимает ксорелто.", "Вечером ксорелто снова.", redactor: redactor, for: self), words = fixture.words
            try fixture.correct("ксорелто", in: 0, to: "Кселода 20 мг")
            await words.settle()
            XCTAssertEqual(fixture.texts, ["Принимает Кселода 20 мг.", "Вечером Кселода снова."])
            // After cleanup nothing joins the dose with the word, so the word is corrected alone.
            if redactor == nil { try fixture.correct("Кселода 20 мг", in: 0, to: "Ксарелто 20 мг") } else { try fixture.correct("Кселода", in: 0, to: "Ксарелто") }
            await words.settle()
            if redactor != nil {
                XCTAssertEqual(words.notice?.others?.count, 1)
                words.correctOthers()
                await words.settle()
            }
            XCTAssertEqual(fixture.texts, ["Принимает Ксарелто 20 мг.", "Вечером Ксарелто снова."])
            XCTAssertEqual(fixture.dictionary.words.map(\.replacement), ["Ксарелто"])
            XCTAssertEqual(fixture.dictionary.words.map(\.triggers), [["ксорелто"]])
        }
    }

    func testTheOtherPlacesAreFoundByTheWordWithoutWhatWasTypedBesideIt() async throws {
        let fixture = try await MobileWordFixture("Откройте печи.", "Это печи.", for: self), words = fixture.words
        for (shown, written, all) in [("печи", "Pichu 2", ["Откройте Pichu 2.", "Это Pichu."]), ("Pichu 2", "Pichi 2", ["Откройте Pichi 2.", "Это Pichi."])] {
            try fixture.correct(shown, in: 0, to: written)
            await words.settle()
            XCTAssertEqual(words.notice?.others?.count, 1)
            words.correctOthers()
            await words.settle()
            XCTAssertEqual(fixture.texts, all)
        }
    }

    func testTheLastCorrectionOfAPlaceIsTheOneToRemember() async throws {
        let fixture = try await MobileWordFixture("Откройте Пичи, спросил Касанов.", for: self), words = fixture.words
        // A slip of the finger, noticed at once.
        try fixture.correct("Пичи", in: 0, to: "Pihci")
        await words.settle()
        try fixture.correct("Pihci", in: 0, to: "Pichi")
        await words.settle()
        XCTAssertEqual(fixture.dictionary.words.map(\.replacement), ["Pichi"])
        XCTAssertEqual(fixture.dictionary.words.map(\.triggers), [["Пичи"]])
        words.undoNotice()
        await words.settle()
        XCTAssertEqual(fixture.texts, ["Откройте Pihci, спросил Касанов."])
        XCTAssertEqual(fixture.dictionary.words.map(\.replacement), ["Pihci"], "The text and the dictionary go back together")
        words.undoLatest()
        await words.settle()
        XCTAssertEqual(fixture.texts, fixture.original)
        XCTAssertTrue(fixture.dictionary.words.isEmpty)

        // The wrong one of two people was chosen first. Both stay as they were.
        try fixture.dictionary.add("Гасанов")
        try fixture.dictionary.add("Хасанов")
        try fixture.correct("Касанов", in: 0, to: "Хасанов")
        await words.settle()
        try fixture.correct("Хасанов", in: 0, to: "Гасанов")
        await words.settle()
        XCTAssertEqual(fixture.dictionary.words.map(\.replacement), ["Хасанов", "Гасанов"])
        XCTAssertEqual(fixture.dictionary.words.map(\.triggers), [[], ["Касанов"]])
    }

    func testASlipIsForgottenEvenAfterAnotherWordWasCorrected() async throws {
        let fixture = try await MobileWordFixture("Откройте Пичи и ксорелто.", for: self), words = fixture.words
        for (shown, written) in [("Пичи", "Pihci"), ("ксорелто", "Ксарелто"), ("Pihci", "Pichi")] {
            try fixture.correct(shown, in: 0, to: written)
            await words.settle()
        }
        XCTAssertEqual(fixture.texts, ["Откройте Pichi и Ксарелто."])
        XCTAssertEqual(Set(fixture.dictionary.words.map(\.replacement)), ["Pichi", "Ксарелто"])
        words.undoNotice()
        await words.settle()
        XCTAssertEqual(Set(fixture.dictionary.words.map(\.replacement)), ["Pihci", "Ксарелто"])
        words.undoLatest()
        words.undoLatest()
        await words.settle()
        XCTAssertEqual(fixture.texts, fixture.original)
        XCTAssertTrue(fixture.dictionary.words.isEmpty)
    }

    /// The owner corrected one word in seven recordings and the app never said that nothing had been saved.
    func testTheLineSaysWhatTheDictionaryGotFromACorrection() async throws {
        let fixture = try await MobileWordFixture("Сегодня ГИГМ пишет текст.", "Потом GигM пишет дом.", "Там GigaAM 20 мг.", for: self)
        func outcome(_ shown: String, _ paragraph: Int, _ text: String) async throws -> MobileWordDictionary.Outcome? {
            try fixture.correct(shown, in: paragraph, to: text)
            await fixture.words.settle()
            guard case let .corrected(_, outcome, _) = fixture.words.notice?.kind else { return nil }
            return outcome
        }
        let first = try await outcome("ГИГМ", 0, "GigaAM")
        XCTAssertEqual(first, .saved)
        XCTAssertEqual(fixture.texts[1], "Потом GigaAM пишет дом.", "Another spelling of the name is found by what was learned")
        XCTAssertEqual(fixture.dictionary.words.map(\.replacement), ["GigaAM"])
        let ordinary = try await outcome("дом", 1, "том")
        XCTAssertEqual(ordinary, .ordinary)
        let amount = try await outcome("20 мг", 2, "30 мг")
        XCTAssertEqual(amount, .unsuitable)
        XCTAssertEqual(fixture.dictionary.words.map(\.replacement), ["GigaAM"])
        XCTAssertEqual(try MobileTranscriptNotice.lineLimit(for: XCTUnwrap(fixture.words.notice)), 8, "The largest text needs more than three lines")
        let texts = [nil, .saved, .savedWithout(heard: "печи"), .known, .ordinary, .unsuitable, .failed].map { MobileTranscriptNotice.message($0) }
            + [.saved, .known].map { MobileTranscriptNotice.message($0, hasSound: true) }
        XCTAssertEqual(Set(texts).count, texts.count)
        XCTAssertFalse(texts.contains { $0.contains("transcript.word") }, "Every message is translated")
    }

    func testAWordPutBackAtOnceLeavesNoTrace() async throws {
        let fixture = try await MobileWordFixture("Откройте Пичи сегодня.", for: self), words = fixture.words
        try fixture.correct("Пичи", in: 0, to: "Pichi")
        await words.settle()
        try fixture.correct("Pichi", in: 0, to: "Пичи")
        await words.settle()
        XCTAssertEqual(fixture.texts, fixture.original)
        XCTAssertTrue(fixture.dictionary.words.isEmpty)
        XCTAssertEqual(words.notice?.kind, .corrected(places: 1, dictionary: nil, isHidden: false))
    }

    /// "Pichi" has got another mishearing meanwhile, and only the one that was put back is forgotten.
    func testAWordPutBackIsNotChangedByTheNextCorrection() async throws {
        let fixture = try await MobileWordFixture("Откройте Пичи сегодня.", "А Пиччи закрыт.", "Завтра Пичы работает.", for: self)
        for (shown, paragraph, written) in [("Пичи", 0, "Pichi"), ("Пиччи", 1, "Pichi"), ("Pichi", 0, "Пичи"), ("Пичы", 2, "Pichi")] {
            try fixture.correct(shown, in: paragraph, to: written)
            await fixture.words.settle()
        }
        XCTAssertEqual(fixture.texts, ["Откройте Пичи сегодня.", "А Pichi закрыт.", "Завтра Pichi работает."])
        XCTAssertEqual(fixture.dictionary.words.map(\.triggers), [["Пиччи", "Пичы"]])
    }

    /// The dictionary has learned a similar word since the recording was made.
    func testAWordPutBackIsKeptFromTheDictionary() async throws {
        let fixture = try await MobileWordFixture("Назначили амлодепин.", for: self), words = fixture.words
        try fixture.correct("амлодепин", in: 0, to: "Амлотоп")
        await words.settle()
        try fixture.dictionary.add("амлодипин")
        try fixture.correct("Амлотоп", in: 0, to: "амлодепин")
        await words.settle()
        XCTAssertEqual(fixture.dictionary.words.map(\.replacement), ["амлодепин", "амлодипин"])
        words.correctAll()
        await words.settle()
        XCTAssertEqual(words.notice?.kind, .nothingToCorrect)
        XCTAssertEqual(fixture.texts, fixture.original)
    }

    /// The person had taught the app a wrong spelling, which also stands at the start of a sentence.
    func testAWordPutBackAtTheStartOfASentenceIsKept() async throws {
        let fixture = try await MobileWordFixture("Омепразол по утрам, омепразол вечером.", for: self), words = fixture.words
        try fixture.dictionary.add("омепрозол")
        words.correctAll()
        await words.settle()
        XCTAssertEqual(fixture.texts, ["Омепрозол по утрам, омепрозол вечером."])
        try fixture.correct("Омепрозол", in: 0, to: "Омепразол")
        await words.settle()
        XCTAssertEqual(fixture.dictionary.words.map(\.replacement), ["омепразол", "омепрозол"])
        words.correctAll()
        await words.settle()
        XCTAssertEqual(words.notice?.kind, .nothingToCorrect)
        XCTAssertEqual(fixture.texts[0].prefix(9), "Омепразол")
    }

    /// Cleanup of private words forgets what recognition wrote, so the word itself tells which place it is.
    func testTheLastCorrectionOfAPlaceCountsWithCleanupToo() async throws {
        let redactor = MobileWordRedactor(secret: "Иванов")
        let fixture = try await MobileWordFixture("Звонил Касанов и Гасанов.", hasLongRows: true, redactor: redactor, for: self), words = fixture.words
        try fixture.dictionary.add("Хасанов")
        for (shown, written, learned) in [
            ("Касанов", "Хасанов", ["Хасанов": ["Касанов"]]), ("Хасанов", "Касанов", ["Касанов": [], "Хасанов": []]), ("Касанов", "Хасанов", ["Хасанов": ["Касанов"]]),
        ] {
            try fixture.correct(shown, in: 0, to: written)
            await words.settle()
            XCTAssertEqual(Dictionary(uniqueKeysWithValues: fixture.dictionary.words.map { ($0.replacement, $0.triggers) }), learned)
        }
        // The same name stands twice in the row now, and what is corrected is the other one.
        try fixture.correct("Гасанов", in: 0, to: "Хасанов")
        await words.settle()
        let last = try XCTUnwrap(fixture.texts[0].range(of: "Хасанов", options: .backwards))
        words.correct("Хасанов", at: NSRange(last, in: fixture.texts[0]), of: words.paragraphs[0].id, to: "Петров")
        await words.settle()
        XCTAssertEqual(fixture.texts, ["Звонил Хасанов и Петров."])
        XCTAssertTrue(fixture.dictionary.words.contains { $0.replacement == "Хасанов" && $0.triggers.contains("Касанов") })
    }

    /// The wrong name was written wherever the word was heard, and the right one is chosen in another place.
    func testAWrongChoiceIsMadeGoodInAnotherPlace() async throws {
        for redactor in [nil, MobileWordRedactor(secret: "Иванов")] {
            let fixture = try await MobileWordFixture("Звонил Касанов.", "Нет, Касанов писал.", redactor: redactor, for: self), words = fixture.words
            try fixture.dictionary.add("Хасанов")
            try fixture.dictionary.add("Гасанов")
            for (paragraph, shown, written) in [(0, "Касанов", "Хасанов"), (1, "Хасанов", "Гасанов")] {
                try fixture.correct(shown, in: paragraph, to: written)
                await words.settle()
            }
            // After cleanup nothing tells that the first name was the same one.
            XCTAssertEqual(fixture.texts, [redactor == nil ? "Звонил Гасанов." : "Звонил Хасанов.", "Нет, Гасанов писал."])
            XCTAssertEqual(
                Dictionary(uniqueKeysWithValues: fixture.dictionary.words.map { ($0.replacement, $0.triggers) }), ["Гасанов": ["Касанов"], "Хасанов": []]
            )
        }
    }

    /// The first "Pichi" still stands in the recording when the second one turns out to be a stove.
    func testAWordTaughtTwiceIsNotForgottenWithOneOfItsPlaces() async throws {
        let fixture = try await MobileWordFixture(
            paragraphs: ["Открой печи и закрой печи."],
            hasLongRows: true,
            checkSpelling: { _, _ in false },
            for: self
        )
        let words = fixture.words
        var stages: [String] = []
        for _ in 0..<2 {
            try fixture.correct("печи", in: 0, to: "Pichi")
            await words.settle()
            stages.append("\(fixture.texts), \(String(describing: words.notice?.kind)), \(fixture.dictionary.words.map(\.replacement))")
        }
        let last = try XCTUnwrap(fixture.texts[0].range(of: "Pichi", options: .backwards))
        words.correct("Pichi", at: NSRange(last, in: fixture.texts[0]), of: words.paragraphs[0].id, to: "печку")
        await words.settle()
        XCTAssertEqual(fixture.texts, ["Открой Pichi и закрой печку."])
        XCTAssertEqual(fixture.dictionary.words.map(\.replacement), ["Pichi"], "After each tap: \(stages)")
        XCTAssertEqual(fixture.dictionary.words.map(\.triggers), [[]], "An ordinary word is never a rule")
        let saved = try await fixture.savedTexts()
        XCTAssertEqual(saved, fixture.texts)
    }

    /// Two identical corrections, then both places are changed, in either order. The second
    /// place is still the same one when a longer word is written before it.
    func testRepeatedSpellingBelongsToEachPlaceUntilBothAreChanged() async throws {
        for redactor in [nil, MobileWordRedactor(secret: "Иванов")] {
            for lastFirst in [false, true] {
                try await self.checkBothPlaces(lastFirst: lastFirst, redactor: redactor)
            }
        }
    }

    private func checkBothPlaces(lastFirst: Bool, redactor: MobileWordRedactor?) async throws {
        let fixture = try await MobileWordFixture("Открой печи и закрой печи.", hasLongRows: true, redactor: redactor, for: self)
        let words = fixture.words
        for _ in 0..<2 { try fixture.correct("печи", in: 0, to: "Ефремцев") }
        await words.settle()
        let entry = try XCTUnwrap(fixture.dictionary.words.first)
        XCTAssertEqual(entry.replacement, "Ефремцев")
        XCTAssertTrue(entry.triggers.isEmpty)
        let both = ["Открой Ефремцев и закрой Ефремцев."]
        XCTAssertEqual(fixture.texts, both)

        let range = try XCTUnwrap(fixture.texts[0].range(of: "Ефремцев", options: lastFirst ? .backwards : []))
        words.correct("Ефремцев", at: NSRange(range, in: fixture.texts[0]), of: words.paragraphs[0].id, to: "печку")
        await words.settle()
        let one = [lastFirst ? "Открой Ефремцев и закрой печку." : "Открой печку и закрой Ефремцев."]
        XCTAssertEqual(fixture.texts, one)
        XCTAssertEqual(fixture.dictionary.words, [entry])
        try fixture.correct("Ефремцев", in: 0, to: "дверь")
        await words.settle()
        XCTAssertEqual(fixture.texts, [lastFirst ? "Открой дверь и закрой печку." : "Открой печку и закрой дверь."])
        XCTAssertTrue(fixture.dictionary.words.isEmpty, "An obsolete lesson cannot keep a spelling alive")

        let page = try await fixture.openAgain()
        for expected in [one, both, ["Открой Ефремцев и закрой печи."], fixture.original] {
            page.undoLatest()
            await page.settle()
            XCTAssertEqual(page.paragraphs.map(\.text), expected)
            let saved = try await fixture.savedTexts()
            XCTAssertEqual(saved, expected)
            XCTAssertEqual(fixture.dictionary.words, expected == fixture.original ? [] : [entry])
        }
    }

    func testUndoingTheFirstOfTwoRecordingsKeepsTheSecondLesson() async throws {
        let fixture = try await MobileWordFixture("Открой Пичи.", for: self)
        let other = try await fixture.another("Закрой Пичи.")
        try fixture.correct("Пичи", in: 0, to: "Pichi")
        await fixture.words.settle()
        let original = try XCTUnwrap(fixture.dictionary.words.first)
        let paragraph = try XCTUnwrap(other.paragraphs.first)
        other.correct("Пичи", at: (paragraph.text as NSString).range(of: "Пичи"), of: paragraph.id, to: "Pichi")
        await other.settle()
        XCTAssertEqual(other.paragraphs.map(\.text), ["Закрой Pichi."])
        let page = try await fixture.openAgain()
        page.undoLatest()
        await page.settle()
        let saved = try await fixture.savedTexts()
        XCTAssertEqual(saved, fixture.original)
        XCTAssertEqual(fixture.dictionary.words, [original])
        let correction = try XCTUnwrap(fixture.dictionary.correction())
        XCTAssertEqual(correction([(["Открой Пичи."], "Открой Пичи."), (["Открой печи."], "Открой печи.")], "ru"), [["Открой Pichi."], nil])
        other.undoNotice()
        await other.settle()
        XCTAssertEqual(other.paragraphs.map(\.text), ["Закрой Пичи."])
        XCTAssertTrue(fixture.dictionary.words.isEmpty)
    }

    func testAWordSaidTwiceIsWrittenOnce() async throws {
        for hasLongRows in [false, true] {
            let fixture = try await MobileWordFixture("Ну да да да конечно.", hasLongRows: hasLongRows, for: self), words = fixture.words
            for shown in ["да да да", "да конечно"] {
                try fixture.correct(shown, in: 0, to: "да")
                await words.settle()
            }
            XCTAssertEqual(fixture.texts, ["Ну да."])
            let saved = try await fixture.savedTexts()
            XCTAssertEqual(saved, fixture.texts)
            words.undoLatest()
            words.undoLatest()
            await words.settle()
            XCTAssertEqual(fixture.texts, fixture.original)
        }
    }

    func testAnotherPlaceAddsToWhatWasRemembered() async throws {
        let fixture = try await MobileWordFixture("Звонил Эфремцев.", "Нет, Эфремцев старший.", for: self), words = fixture.words
        try fixture.correct("Эфремцев", in: 0, to: "Ефремцев")
        await words.settle()
        XCTAssertEqual(fixture.texts, ["Звонил Ефремцев.", "Нет, Ефремцев старший."])
        try fixture.correct("Ефремцев", in: 1, to: "Ефремцов")
        await words.settle()
        XCTAssertEqual(Set(fixture.dictionary.words.map(\.replacement)), ["Ефремцев", "Ефремцов"], "Two people")
    }

    /// The page of a recording comes and goes, the menu command still takes back the word with its text.
    func testUndoAfterThePageWasLeftForgetsTheWordToo() async throws {
        let fixture = try await MobileWordFixture("Откройте Пичи сегодня.", for: self)
        try fixture.correct("Пичи", in: 0, to: "Pichi")
        await fixture.words.settle()
        let page = try await fixture.openAgain()
        XCTAssertEqual(page.paragraphs.map(\.text), ["Откройте Pichi сегодня."])
        page.undoLatest()
        await page.settle()
        XCTAssertEqual(page.paragraphs.map(\.text), fixture.original)
        XCTAssertTrue(fixture.dictionary.words.isEmpty)
        let saved = try await fixture.savedTexts()
        XCTAssertEqual(saved, fixture.original)
    }

    /// Every recording takes back its own latest corrections, however many others were made elsewhere since.
    func testUndoForgetsTheWordAfterManyCorrectionsOfAnotherRecording() async throws {
        let fixture = try await MobileWordFixture("Откройте Пичи сегодня.", for: self)
        try fixture.correct("Пичи", in: 0, to: "Pichi")
        await fixture.words.settle()
        let other = try await fixture.another("Придём сегодня."), words = ["сегодня", "завтра"]
        for count in 0..<50 {
            let shown = words[count % 2], place = NSRange(location: 7, length: shown.count)
            other.correct(shown, at: place, of: other.paragraphs[0].id, to: words[(count + 1) % 2])
            await other.settle()
        }
        XCTAssertEqual(other.paragraphs.map(\.text), ["Придём сегодня."])
        XCTAssertEqual(fixture.dictionary.words.map(\.replacement), ["Pichi"])

        let page = try await fixture.openAgain()
        page.undoLatest()
        await page.settle()
        XCTAssertEqual(page.paragraphs.map(\.text), fixture.original)
        XCTAssertEqual(fixture.dictionary.words.map(\.replacement), [], "The word would come back in the next recording")
    }

    func testCorrectionsMadeOneAfterAnotherAllArrive() async throws {
        let fixture = try await MobileWordFixture("Звонил Эфремцев про ксорелто и Пичи.", for: self)
        try fixture.correct("Эфремцев", in: 0, to: "Олег Ефремцев")
        try fixture.correct("ксорелто", in: 0, to: "Ксарелто")
        try fixture.correct("Пичи", in: 0, to: "Pichi")
        XCTAssertEqual(fixture.texts, ["Звонил Олег Ефремцев про Ксарелто и Pichi."])
        await fixture.words.settle()
        XCTAssertEqual(fixture.texts, ["Звонил Олег Ефремцев про Ксарелто и Pichi."])
        let saved = try await fixture.savedTexts()
        XCTAssertEqual(saved, fixture.texts)
        XCTAssertEqual(fixture.accepted.count, 3)
    }

    func testReturningWhileTheLastEditSavesStillCopiesTheEditedWords() async throws {
        let redactor = MobileWordRedactor(secret: "Ефремцев")
        let fixture = try await MobileWordFixture("Откройте Пичи сегодня.", "Окно закройте.", redactor: redactor, for: self)
        let other = try await fixture.holdRecording(by: redactor)
        defer { redactor.isHeld = false }
        let words = fixture.words
        words.endEditing = {
            words.endEditing = nil
            do { try fixture.correct("Пичи", in: 0, to: "Pichi") }
            catch { XCTFail("Could not finish editing: \(error)") }
        }
        let leaving = Task { await words.finishEditing() }
        for _ in 0..<100 where words.isEditing { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(words.isEditing)
        XCTAssertEqual(fixture.texts.first, "Откройте Pichi сегодня.")
        leaving.cancel()
        let sending = Task { await MobileMeetingRoot.saved(fixture.session, with: words) }
        redactor.isHeld = false
        try await other.value
        await leaving.value
        let sent = await sending.value
        XCTAssertTrue(MeetingTranscriptExporter.text(for: sent).contains("Откройте Pichi сегодня."))
        let stored = try await fixture.savedTexts()
        XCTAssertEqual(stored.first, "Откройте Pichi сегодня.")
    }

    /// Copy and export ask for the recording right after the tap, before the correction is saved.
    func testWhatIsSentOutHasTheWordsOnTheScreen() async throws {
        let fixture = try await MobileWordFixture("Звонил Эфремцев про ксорелто.", for: self)
        try fixture.correct("Эфремцев", in: 0, to: "Ефремцев")
        try fixture.correct("ксорелто", in: 0, to: "Ксарелто")
        let sent = await MobileMeetingRoot.saved(fixture.session, with: fixture.words)
        XCTAssertTrue(MeetingTranscriptExporter.text(for: sent).contains("Звонил Ефремцев про Ксарелто."))
        let stored = try await fixture.savedTexts()
        XCTAssertEqual(stored, ["Звонил Ефремцев про Ксарелто."], "An exported file is made from the stored recording")

        let other = try await fixture.another("Пичи и ксорелто.").session
        let untouched = await MobileMeetingRoot.saved(other, with: fixture.words), alone = await MobileMeetingRoot.saved(other, with: nil)
        XCTAssertEqual(untouched, other, "The page may still hold the words of the recording before")
        XCTAssertEqual(alone, other)
    }

    /// A participant is renamed or a row rewritten, and Copy is tapped before the page has read the text again.
    func testWhatIsSentOutHasAnotherChangeOfTheRecordingToo() async throws {
        let fixture = try await MobileWordFixture("Звонил Эфремцев про ксорелто.", for: self), person = fixture.session.speakers[0].id
        let renamed = try await fixture.coordinator.renameSpeaker(sessionID: fixture.session.id, speakerID: person, to: "Мария")
        XCTAssertEqual(fixture.words.session.speakers[0].displayName, "Анна", "The page has not read the recording again")
        let sent = await MobileMeetingRoot.saved(renamed, with: fixture.words)
        XCTAssertEqual(sent, renamed)

        try fixture.correct("Эфремцев", in: 0, to: "Ефремцев")
        let both = await MobileMeetingRoot.saved(renamed, with: fixture.words), text = MeetingTranscriptExporter.text(for: both)
        XCTAssertEqual(both.speakers[0].displayName, "Мария")
        XCTAssertTrue(text.contains("Звонил Ефремцев про ксорелто."), text)
    }

    /// The first correction reaches the row of the second one before that is saved.
    func testACorrectionThatWaitsNeverLeavesTheScreen() async throws {
        let fixture = try await MobileWordFixture("Откройте Пичи.", "Пичи и ксорелто.", hasLongRows: true, for: self)
        var shown: [String] = []
        let watch = fixture.words.$paragraphs.sink { shown.append($0[1].text) }
        defer { watch.cancel() }
        try fixture.correct("Пичи", in: 0, to: "Pichi")
        try fixture.correct("ксорелто", in: 1, to: "Ксарелто")
        await fixture.words.settle()
        XCTAssertEqual(shown, ["Пичи и ксорелто.", "Пичи и ксорелто.", "Пичи и Ксарелто.", "Pichi и Ксарелто."])
        let saved = try await fixture.savedTexts()
        XCTAssertEqual(saved, ["Откройте Pichi.", "Pichi и Ксарелто."])
    }

    func testATapOffersPeopleOfTheRecordingAndTheHeardWord() async throws {
        let fixture = try await MobileWordFixture("Звонил Эфремцев вчера.", speaker: "Олег Ефремцев", for: self), words = fixture.words
        let place = try fixture.place(of: "Эфремцев", in: 0)
        let offer = await words.offer(at: place, in: words.paragraphs[0])
        XCTAssertEqual(offer, .init(place: place, words: ["Ефремцев"], heard: nil))
        try fixture.correct("Эфремцев", in: 0, to: "Ефремцев")
        await words.settle()
        let corrected = await words.offer(at: place, in: words.paragraphs[0])
        XCTAssertEqual(corrected?.heard, "Эфремцев")
        XCTAssertEqual(corrected?.words, [], "The word that stands there is no suggestion")
        let ordinary = try await words.offer(at: fixture.place(of: "вчера", in: 0), in: words.paragraphs[0])
        XCTAssertEqual(ordinary?.words, [])
        XCTAssertNil(ordinary?.heard)
    }

    /// Someone who never needs medicines should not see them, unless one was clearly said.
    func testADictionaryThatIsOffOffersOnlyACertainWordAndThenItself() async throws {
        let fixture = try await MobileWordFixture("Назначили Эликвиз и ксорелту.", "Омепрозол отменили.", for: self), words = fixture.words
        let medicine = try XCTUnwrap(fixture.dictionary.lists.first { $0.id == "medicine" })
        XCTAssertFalse(words.hasDictionary)
        let certain = try await words.offer(at: fixture.place(of: "Эликвиз", in: 0), in: words.paragraphs[0])
        XCTAssertEqual(certain?.words, ["Эликвис"])
        let doubtful = try await words.offer(at: fixture.place(of: "ксорелту", in: 0), in: words.paragraphs[0])
        XCTAssertEqual(doubtful?.words, [])

        try fixture.correct("Эликвиз", in: 0, to: "Эликвис")
        await words.settle()
        XCTAssertEqual(words.notice?.list, medicine)
        words.turnOn(medicine)
        await words.settle()
        XCTAssertEqual(fixture.texts, ["Назначили Эликвис и ксорелту.", "Омепразол отменили."])
        XCTAssertEqual(words.notice?.kind, .turnedOn(medicine, places: 1))
        XCTAssertTrue(words.hasDictionary)
        let sure = try await words.offer(at: fixture.place(of: "ксорелту", in: 0), in: words.paragraphs[0])
        XCTAssertEqual(sure?.words.first, "Ксарелто", "A dictionary that is on may guess")

        words.undoNotice()
        await words.settle()
        XCTAssertEqual(fixture.texts, ["Назначили Эликвис и ксорелту.", "Омепрозол отменили."])
        XCTAssertTrue(fixture.dictionary.enabled.isEmpty)
    }

    func testADictionaryThatFoundNothingIsTurnedOffByTheSameUndo() async throws {
        let fixture = try await MobileWordFixture("Пили Эликвис.", "Пришёл Эфремцев.", for: self), words = fixture.words
        try fixture.correct("Эфремцев", in: 1, to: "Ефремцев")
        await words.settle()
        let medicine = try XCTUnwrap(fixture.dictionary.lists.first { $0.id == "medicine" })
        words.turnOn(medicine)
        await words.settle()
        XCTAssertEqual(words.notice?.kind, .turnedOn(medicine, places: 0))
        words.undoLatest()
        await words.settle()
        XCTAssertTrue(fixture.dictionary.enabled.isEmpty)
        XCTAssertEqual(fixture.texts, ["Пили Эликвис.", "Пришёл Ефремцев."], "One step at a time")
        words.undoLatest()
        await words.settle()
        XCTAssertEqual(fixture.texts, fixture.original)
    }

    func testADictionaryStaysOffWhenTheRecordingIsBusy() async throws {
        let redactor = MobileWordRedactor(secret: "Ефремцев")
        let fixture = try await MobileWordFixture("Омепрозол отменили.", redactor: redactor, for: self)
        let medicine = try XCTUnwrap(fixture.dictionary.lists.first { $0.id == "medicine" }), busy = try await fixture.holdRecording(by: redactor)
        fixture.words.turnOn(medicine)
        await fixture.words.settle()
        XCTAssertEqual(fixture.words.notice?.kind, .failed(AppLocalization.text("transcript.word.busy")))
        XCTAssertTrue(fixture.dictionary.enabled.isEmpty, "Nothing shows that it is on")
        redactor.isHeld = false
        try await busy.value
        XCTAssertEqual(fixture.texts, fixture.original)
    }

    func testTheWholeDictionaryCorrectsAnOlderRecording() async throws {
        let fixture = try await MobileWordFixture("Назначили амлодепин.", "Амлодепина хватит на месяц.", for: self), words = fixture.words
        try fixture.dictionary.add("амлодипин")
        words.correctAll()
        await words.settle()
        XCTAssertEqual(fixture.texts, ["Назначили амлодипин.", "Амлодипина хватит на месяц."])
        XCTAssertEqual(words.notice?.kind, .corrected(places: 2, dictionary: nil, isHidden: false))
        words.correctAll()
        await words.settle()
        XCTAssertEqual(words.notice?.kind, .nothingToCorrect)
        XCTAssertEqual(words.notice?.canUndo, false)
        XCTAssertEqual(fixture.accepted.count, 1)
    }

    /// A dot beside the word is no part of the place, and the name would get one more with every correction.
    func testANameWithASignIsWrittenOnceHoweverOftenItIsCorrected() async throws {
        let fixture = try await MobileWordFixture("Пишем на .net сегодня.", "Это дотнет.", hasLongRows: true, for: self), words = fixture.words
        try fixture.correct("дотнет", in: 1, to: ".NET")
        await words.settle()
        try fixture.correct("net", in: 0, to: ".NET")
        XCTAssertEqual(fixture.texts, ["Пишем на .NET сегодня.", "Это .NET."], "Shown before anything is saved")
        await words.settle()
        let saved = try await fixture.savedTexts(), saves = fixture.accepted.count
        XCTAssertEqual(saved, ["Пишем на .NET сегодня.", "Это .NET."])

        try fixture.correct("NET", in: 0, to: ".NET")
        words.correctAll()
        await words.settle()
        XCTAssertEqual(fixture.texts, saved)
        XCTAssertEqual(words.notice?.kind, .nothingToCorrect)
        XCTAssertEqual(fixture.accepted.count, saves, "Nothing was left to save")
        let offer = try await words.offer(at: fixture.place(of: "NET", in: 0), in: words.paragraphs[0])
        XCTAssertEqual(offer?.heard, "net")
        XCTAssertEqual(offer?.words, [], "The word that stands there is no suggestion")
    }

    func testCleanupHidesThePrivateWordAndTheLineSaysSo() async throws {
        let fixture = try await MobileWordFixture("Звонил Эфремцев вчера.", redactor: MobileWordRedactor(secret: "Ефремцев"), for: self)
        try fixture.correct("Эфремцев", in: 0, to: "Ефремцев")
        await fixture.words.settle()
        XCTAssertEqual(fixture.texts, ["Звонил [PRIVATE] вчера."])
        XCTAssertEqual(fixture.words.notice?.kind, .corrected(places: 1, dictionary: .saved, isHidden: true))
        let saved = try await fixture.savedTexts()
        XCTAssertEqual(saved, fixture.texts)
    }

    func testARecordingThatChangedMeanwhileKeepsItsTextAndSaysSo() async throws {
        let fixture = try await MobileWordFixture("Откройте Пичи сегодня.", for: self), row = fixture.session.transcriptSegments[1]
        _ = try await fixture.coordinator.editTranscriptText(sessionID: fixture.session.id, segmentID: row.id, text: "окно", expectedRevision: row.revision)
        try fixture.correct("Пичи", in: 0, to: "Pichi")
        await fixture.words.settle()
        XCTAssertEqual(fixture.words.notice?.kind, .failed(AppLocalization.text("transcript.word.changed")))
        XCTAssertEqual(fixture.texts, fixture.original)
        XCTAssertTrue(fixture.dictionary.words.isEmpty, "A correction that failed teaches nothing")
        let saved = try await fixture.savedTexts()
        XCTAssertEqual(saved, ["Откройте окно сегодня."])
    }

    func testWaitsForAnotherShortChangeAndSaysWhenTheRecordingStaysBusy() async throws {
        let redactor = MobileWordRedactor(secret: "Ефремцев")
        let fixture = try await MobileWordFixture("Откройте Пичи сегодня.", "Окно закройте.", redactor: redactor, for: self)
        let long = try await fixture.holdRecording(by: redactor)
        try fixture.correct("Пичи", in: 0, to: "Pichi")
        await fixture.words.settle()
        XCTAssertEqual(fixture.words.notice?.kind, .failed(AppLocalization.text("transcript.word.busy")))
        XCTAssertEqual(fixture.texts, fixture.original)
        redactor.isHeld = false
        try await long.value

        let short = try await fixture.holdRecording(by: redactor)
        try fixture.correct("Пичи", in: 0, to: "Pichi")
        try await Task.sleep(nanoseconds: 300_000_000)
        redactor.isHeld = false
        try await short.value
        await fixture.words.settle()
        XCTAssertEqual(fixture.texts[0], "Откройте Pichi сегодня.")
    }

    /// A new transcription will replace the text, so a word corrected now would be lost.
    func testATextThatWaitsForTranscriptionSaysWhenItCanBeCorrected() async throws {
        let fixture = try await MobileWordFixture("Откройте Пичи сегодня.", for: self), words = fixture.words
        XCTAssertTrue(words.isReady())
        let another = Task { try await fixture.coordinator.retryProcessing(sessionID: UUID()) }
        while !fixture.coordinator.queueProcessing(sessionID: fixture.session.id) { await Task.yield() }
        XCTAssertFalse(words.isReady())
        XCTAssertEqual(words.notice?.kind, .failed(AppLocalization.text("transcript.word.busy")))
        _ = await another.result
        for _ in 0..<500 where words.isUnfinished { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(words.isReady())
    }

    /// The page lets go of the text as soon as the account begins to change, while the correction is still on its way.
    func testAChangeOfTheAccountWaitsForTheCorrection() async throws { try await self.changeAccount(isTyped: false) }

    func testAChangeOfTheAccountTakesTheWordBeingTyped() async throws { try await self.changeAccount(isTyped: true) }

    private func changeAccount(isTyped: Bool) async throws {
        let previous = PrivateProfileStorage.current, wasAdmitted = PrivateProfileStorage.acceptsNewWork
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MobileTranscriptWordsTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            PrivateProfileStorage.select(previous)
            if !wasAdmitted { PrivateProfileStorage.closeAdmission() }
            try? FileManager.default.removeItem(at: root)
        }
        try PrivateProfileStorage.select(PrivateProfileStorage.proposed(context: nil, generation: UUID(), legacyRootDirectory: root))
        let fixture = try await MobileWordFixture("Откройте Пичи сегодня.", for: self)
        let profiles = PrivateProfileService()
        var textsWhenClosed: [String]?, wordsWhenClosed: [String]?
        try profiles.configure(isBusy: { false }, prepare: {}, activate: { _ in }, conceal: {
            textsWhenClosed = try await fixture.savedTexts()
            wordsWhenClosed = fixture.dictionary.words.map(\.replacement)
        })
        var words: MobileTranscriptWords? = MobileTranscriptWords(
            fixture.words.paragraphs, of: fixture.session, coordinator: fixture.coordinator, dictionary: fixture.dictionary, profiles: profiles
        ) { _ in }
        let place = try fixture.place(of: "Пичи", in: 0), id = fixture.words.paragraphs[0].id
        if isTyped {
            // The text on the page keeps the words until the keyboard is gone.
            let page = try XCTUnwrap(words)
            page.endEditing = {
                page.endEditing = nil
                page.correct("Пичи", at: place, of: id, to: "Pichi")
            }
        } else {
            words?.correct("Пичи", at: place, of: id, to: "Pichi")
        }
        words = nil

        let identity = AccountIdentity(issuer: "https://synthetic.invalid", subject: UUID().uuidString, internalUserID: "synthetic")
        let account = AccountContext(identity: identity, organizationID: nil, workspaceID: nil, generation: UUID())
        try await profiles.transition(from: nil, to: account, generation: account.generation)
        XCTAssertEqual(textsWhenClosed, ["Откройте Pichi сегодня."], "Saved before the profile closed")
        XCTAssertEqual(wordsWhenClosed, ["Pichi"])
    }

    func testANewerReadingReplacesTheTextAndAnOlderOneDoesNot() async throws {
        let fixture = try await MobileWordFixture("Откройте Пичи сегодня.", "Окно закройте.", for: self), words = fixture.words
        let (before, old) = (fixture.session, words.paragraphs)
        try fixture.correct("Пичи", in: 0, to: "Pichi")
        await words.settle()
        words.show(old, of: before)
        XCTAssertEqual(fixture.texts, ["Откройте Pichi сегодня.", "Окно закройте."])
        XCTAssertNotNil(words.notice)

        let row = words.session.transcriptSegments[3]
        let next = try await fixture.coordinator.editTranscriptText(sessionID: before.id, segmentID: row.id, text: "Дверь", expectedRevision: row.revision)
        try await words.show(MeetingTranscriptExporter.readingParagraphs(for: next), of: next)
        XCTAssertEqual(fixture.texts, ["Откройте Pichi сегодня.", "Дверь закройте."])
        XCTAssertNil(words.notice, "The line speaks of an earlier change")
        XCTAssertTrue(words.isText(of: next))
        var retried = next
        retried.processingAttempts.append(.init(id: UUID(), startedAt: Date(), stage: .pending, pipelineVersion: 1))
        XCTAssertFalse(words.isText(of: retried), "A new transcription is another text")
    }
}

/// A saved recording, one paragraph for each voice and one row for each word, with a dictionary of its own.
@MainActor
final class MobileWordFixture {
    let words: MobileTranscriptWords
    let dictionary: MobileWordDictionary
    let coordinator: MeetingSessionCoordinator
    let store: MeetingSessionStore
    let session: MeetingSession
    let original: [String]
    private let page: Page

    /// Looks at the text whenever it receives a saved recording.
    private final class Page {
        weak var words: MobileTranscriptWords?
        var texts: [[String]] = []
    }

    var texts: [String] { self.words.paragraphs.map(\.text) }
    /// The text the page had with each recording it received.
    var accepted: [[String]] { self.page.texts }

    /// Recognition gives every word a row of its own, or a whole sentence one long row.
    convenience init(
        _ paragraphs: String..., speaker: String? = nil, hasLongRows: Bool = false, redactor: MobileWordRedactor? = nil, for test: XCTestCase
    ) async throws {
        try await self.init(paragraphs: paragraphs, speaker: speaker, hasLongRows: hasLongRows, redactor: redactor, for: test)
    }

    init(
        paragraphs: [String], speaker: String? = nil, hasLongRows: Bool = false, redactor: MobileWordRedactor? = nil,
        checkSpelling: ((String, String) -> Bool)? = nil, for test: XCTestCase
    ) async throws {
        let name = "MobileWordFixture.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        test.addTeardownBlock { defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: root) }
        let settings = SettingsStore(defaults: defaults)
        let dictionary = MobileWordDictionary(
            folder: root.appendingPathComponent("Dictionaries"),
            settings: settings,
            checkSpelling: checkSpelling
        )
        let store = MeetingSessionStore(rootDirectory: root.appendingPathComponent("Meetings"))
        let services = AppServices(store: store, settings: settings, privacyRedactor: redactor, wordDictionary: { dictionary })
        var session = Self.session(paragraphs, speaker: speaker, hasLongRows: hasLongRows)
        session.piiRedactionEnabled = redactor != nil
        try await store.create(session)
        let loaded = try await store.load(id: session.id), page = Page()
        self.session = try XCTUnwrap(loaded)
        self.store = store
        self.dictionary = dictionary
        self.coordinator = services.meetingSessionCoordinator
        self.page = page
        self.words = try await MobileTranscriptWords(
            MeetingTranscriptExporter.readingParagraphs(for: self.session), of: self.session,
            coordinator: self.coordinator, dictionary: dictionary
        ) { _ in page.texts.append(page.words?.paragraphs.map(\.text) ?? []) }
        page.words = self.words
        self.original = self.words.paragraphs.map(\.text)
        XCTAssertEqual(self.original, paragraphs)
    }

    func place(of word: String, in paragraph: Int) throws -> NSRange {
        let text = self.texts[paragraph]
        return try NSRange(XCTUnwrap(text.range(of: word), "\(word) in \(text)"), in: text)
    }

    func correct(_ word: String, in paragraph: Int, to text: String) throws {
        try self.words.correct(word, at: self.place(of: word, in: paragraph), of: self.words.paragraphs[paragraph].id, to: text)
    }

    /// The page of the same recording, opened once more.
    func openAgain() async throws -> MobileTranscriptWords { try await self.open(self.session.id) }

    /// The page of another recording, corrected by the same dictionary.
    func another(_ paragraph: String) async throws -> MobileTranscriptWords {
        let session = Self.session([paragraph], speaker: nil, hasLongRows: false)
        try await self.store.create(session)
        return try await self.open(session.id)
    }

    private func open(_ id: MeetingSessionID) async throws -> MobileTranscriptWords {
        let saved = try await self.store.load(id: id), session = try XCTUnwrap(saved)
        return try await MobileTranscriptWords(
            MeetingTranscriptExporter.readingParagraphs(for: session), of: session, coordinator: self.coordinator, dictionary: self.dictionary
        ) { _ in }
    }

    /// Another change of the recording, which lasts until the redactor lets it go.
    func holdRecording(by redactor: MobileWordRedactor) async throws -> Task<Void, Error> {
        let saved = try await self.store.load(id: self.session.id), row = try XCTUnwrap(saved?.transcriptSegments.last)
        redactor.isHeld = true
        let change = Task { () throws in
            _ = try await self.coordinator.editTranscriptText(
                sessionID: self.session.id, segmentID: row.id, text: row.text + "!", expectedRevision: row.revision
            )
        }
        for _ in 0..<500 where !redactor.isWaiting { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(redactor.isWaiting, "The other change has begun")
        return change
    }

    func savedTexts() async throws -> [String] {
        let saved = try await self.store.load(id: self.session.id)
        return try await MeetingTranscriptExporter.readingParagraphs(for: XCTUnwrap(saved)).map(\.text)
    }

    private static func session(_ paragraphs: [String], speaker: String?, hasLongRows: Bool) -> MeetingSession {
        let timebase = MeetingTimebaseMetadata(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil)
        var session = MeetingSession(
            configuration: .init(
                mode: .inRoom,
                title: "Synthetic words",
                languageCode: "ru",
                microphone: .init(captureDeviceID: "synthetic", displayName: "Synthetic"),
                audioStorageMode: .memoryOnly
            ),
            startedAt: Date(timeIntervalSince1970: 1_700_000_000), timebase: timebase
        )
        let track = MeetingAudioTrack(
            id: UUID(),
            kind: .microphone,
            sourceIdentifier: "synthetic",
            sourceDisplayName: "Synthetic",
            format: nil,
            timebase: timebase,
            health: .waiting,
            chunks: []
        )
        session.audioTracks = [track]
        session.speakerLabelsEnabled = true
        session.speakers = ["Анна", "Борис"].enumerated().map { index, name in
            var person = MeetingSessionSpeaker(
                id: UUID(),
                displayName: index == 0 ? speaker ?? name : name,
                diarizationClusterID: name,
                trackKind: .microphone,
                isLocalUser: false,
                identityCandidates: []
            )
            person.usesCustomDisplayName = true
            return person
        }
        for (index, text) in paragraphs.enumerated() {
            for word in hasLongRows ? [text[...]] : text.split(separator: " ") {
                let start = Int64(session.transcriptSegments.count * 400)
                var row = MeetingTranscriptSegment(
                    id: UUID(), start: .init(value: start, timescale: 1000), end: .init(value: start + 300, timescale: 1000), sourceTrackID: track.id,
                    speakerID: session.speakers[index % 2].id, text: String(word), revision: 0, status: .final, overlap: .none, completeness: .complete
                )
                row.attributionState = .assigned
                session.transcriptSegments.append(row)
            }
        }
        session.state = .completed
        session.transcriptIsComplete = true
        session.endedAt = session.startedAt.addingTimeInterval(60)
        return session
    }
}

/// Hides one word, and can keep a change of the recording waiting.
@MainActor
final class MobileWordRedactor: TranscriptTextRedacting {
    private let secret: String
    var isHeld = false
    private(set) var isWaiting = false

    init(secret: String) { self.secret = secret }

    func prepareForMeeting() async throws {
        self.isWaiting = self.isHeld
        while self.isHeld { try await Task.sleep(nanoseconds: 10_000_000) }
        self.isWaiting = false
    }

    func redactWithSpans(_ text: String) async throws -> TranscriptTextRedaction {
        let range = (text as NSString).range(of: self.secret)
        guard range.location != NSNotFound else { return .init(text: text, spans: []) }
        return .init(text: (text as NSString).replacingCharacters(in: range, with: "[PRIVATE]"), spans: [.init(range: range, replacement: "[PRIVATE]")])
    }
}
