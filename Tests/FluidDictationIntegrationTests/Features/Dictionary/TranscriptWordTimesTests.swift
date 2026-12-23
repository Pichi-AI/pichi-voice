@testable import FluidVoice_Debug
import XCTest

/// A click on a word plays from it. The moment comes from the model where it gave one. Everything else is an estimate,
/// and says so.
final class TranscriptWordTimesTests: XCTestCase {
    private typealias Heard = TranscriptWordTimes.Heard

    /// What a model heard, one word every half second.
    private func heard(_ text: String, from start: Double = 1) -> [Heard] {
        text.split(separator: " ").enumerated().map { Heard(text: String($1), start: start + Double($0) / 2) }
    }

    private func place(of word: String, in text: String, _ times: TranscriptWordTimes,
                       file: StaticString = #filePath, line: UInt = #line) throws -> TranscriptWordTimes.Place {
        let range = (text as NSString).range(of: word)
        XCTAssertNotEqual(range.location, NSNotFound, "\(word) in \(text)", file: file, line: line)
        return try XCTUnwrap(times.place(of: range), file: file, line: line)
    }

    /// The moments of the words of `text`, or nil where only an estimate is known. A word begins a little after its place.
    private func moments(_ text: String, stored: String?, for original: String? = nil, lasting duration: Double = 60) throws -> [Double?] {
        let times = TranscriptWordTimes(text, stored: stored, for: original ?? text, during: 0...duration)
        var place = NSRange(location: 0, length: 0)
        return try text.split(separator: " ").map { word in
            let rest = NSRange(location: NSMaxRange(place), length: (text as NSString).length - NSMaxRange(place))
            place = (text as NSString).range(of: String(word), options: [], range: rest)
            let found = try XCTUnwrap(times.place(of: place))
            return found.isExact ? ((found.seconds + 0.2) * 100).rounded() / 100 : nil
        }
    }

    func testAWordPlaysFromTheMomentTheModelHeardIt() throws {
        let text = "Ждём Веру, потом начинаем."
        let stored = try XCTUnwrap(TranscriptWordTimes.stored(for: text, heard: self.heard("ждём веру потом начинаем")))
        XCTAssertEqual(stored, "100 50 50 50", "One small number for each word")
        XCTAssertEqual(try self.moments(text, stored: stored), [1, 1.5, 2, 2.5], "Commas and capitals make no other word")
        let times = TranscriptWordTimes(text, stored: stored, for: text, during: 0...4)
        XCTAssertEqual(try self.place(of: "потом", in: text, times), .init(seconds: 1.8, isExact: true),
                       "The sound begins a little before the word, which models notice a moment late")
        // The middle of a word is the word.
        XCTAssertEqual(times.place(of: (text as NSString).range(of: "еру")), .init(seconds: 1.5 + 0.5 * 1 / 5 - 0.25, isExact: true))
        XCTAssertNil(TranscriptWordTimes("", stored: nil, for: "", during: 0...4).place(of: NSRange(location: 0, length: 0)))
    }

    /// A model that names only the beginnings of its phrases gives exact places for them, and estimates inside them.
    func testAnEstimateInsideAPhraseIsNeverCalledExact() throws {
        let text = "Сначала бюджет на год. Потом планы команды и отпуск."
        let stored = try XCTUnwrap(TranscriptWordTimes.stored(for: text, heard: [
            .init(text: "Сначала бюджет на год.", start: 2), .init(text: "Потом планы команды и отпуск.", start: 12),
        ]))
        XCTAssertEqual(stored, "200 - - - 1000 - - - -")
        XCTAssertEqual(try self.moments(text, stored: stored, lasting: 32), [2, nil, nil, nil, 12, nil, nil, nil, nil])
        let times = TranscriptWordTimes(text, stored: stored, for: text, during: 0...32)
        let first = try self.place(of: "планы", in: text, times), last = try self.place(of: "отпуск", in: text, times)
        XCTAssertGreaterThan(first.seconds, 11.7)
        XCTAssertLessThan(first.seconds, last.seconds)
        XCTAssertLessThan(last.seconds, 12 + 20.0 * 23 / 29, "Rather a few words too many than a missed one")

        // Within a second nobody hears the difference.
        let short = TranscriptWordTimes("Да, конечно", stored: "300 -", for: "Да, конечно", during: 0...4)
        XCTAssertTrue(try self.place(of: "конечно", in: "Да, конечно", short).isExact)
    }

    func testWithoutTimesOnlyTheLimitsOfTheSoundAreKnown() throws {
        let text = "One two three four five six seven eight."
        XCTAssertNil(TranscriptWordTimes.stored(for: text, heard: []))
        XCTAssertEqual(TranscriptWordTimes.stored(for: text, heard: self.heard("совсем другие слова сказаны здесь сейчас")),
                       "100 - - - - - - -", "Words the model never heard get no time, but they begin where its words begin")
        let part = TranscriptWordTimes(text, stored: nil, for: text, during: 100...180)
        XCTAssertEqual(try self.place(of: "One", in: text, part), .init(seconds: 99.8, isExact: false),
                       "A text begins with its sound, but nobody told how soon")
        let last = try self.place(of: "eight", in: text, part)
        XCTAssertFalse(last.isExact)
        XCTAssertTrue((140...180).contains(last.seconds), "\(last)")
        // Damaged times are no times.
        for stored in ["", "abc", "1 2", "- - - - - - - -", "-5 99999999999999999999 1 1 1 1 1 1"] {
            XCTAssertNoThrow(try self.moments(text, stored: stored), stored)
        }
        for other in ["1 2", "100 50 50 50 50 50 50 50 50"] {
            XCTAssertEqual(try self.moments(text, stored: other).dropFirst().compactMap { $0 }, [], "Times of another text name wrong places")
        }
    }

    /// Whatever a reader corrects, the other words stay at their moments, and new words take the place of the old ones.
    func testACorrectionKeepsTheTimes() throws {
        let spoken = "let us start with queue books today please"
        let stored = try XCTUnwrap(TranscriptWordTimes.stored(for: spoken, heard: self.heard(spoken)))
        let cases: [(String, [Double?])] = [
            ("let us begin with queue books today please", [1, 1.5, 2, 2.5, 3, 3.5, 4, 4.5]),
            ("let us start with QuickBooks today please", [1, 1.5, 2, 2.5, 3, 4, 4.5]),
            ("let us start with queue books today, dear friends, please", [1, 1.5, 2, 2.5, 3, 3.5, 4, 4, 4, 4.5]),
            ("start with queue books today please", [2, 2.5, 3, 3.5, 4, 4.5]),
            ("let us start with queue books", [1, 1.5, 2, 2.5, 3, 3.5]),
        ]
        for (corrected, expected) in cases {
            let kept = TranscriptWordTimes.stored(stored, for: spoken, corrected: corrected)
            for (word, moments) in zip(corrected.split(separator: " "), zip(try self.moments(corrected, stored: kept, lasting: 6), expected)) {
                // A word without a time of its own lies between its neighbors.
                XCTAssertEqual(moments.0 ?? moments.1 ?? 0, moments.1 ?? 0, accuracy: 0.5, "\(word) in \(corrected)")
            }
        }
        for asLong in [spoken, "let us start with Vera Lane today please"] {
            XCTAssertEqual(TranscriptWordTimes.stored(stored, for: spoken, corrected: asLong), stored, "Two words said as two others")
        }
        XCTAssertEqual(TranscriptWordTimes.stored("1 2", for: spoken, corrected: "let us start"), "1 2", "Times that never fitted stay as they are")
        XCTAssertEqual(TranscriptWordTimes.stored(stored, for: spoken, corrected: ""), "")
    }

    /// A model that rewrites a dictation moves words. A word that was said once is still found.
    func testAWordOfARewrittenTextIsFoundWhereItWasSaid() throws {
        let spoken = "ну в общем завтра встреча с Верой обсудить бюджет и потом отчёт"
        let stored = TranscriptWordTimes.stored(for: spoken, heard: self.heard(spoken))
        let written = "Обсудить бюджет и отчёт: встреча с Верой завтра."
        let times = TranscriptWordTimes(written, stored: stored, for: spoken, during: 0...8)
        for (word, moment) in [("Обсудить", 4.5), ("бюджет", 5), ("отчёт", 6.5), ("встреча", 3), ("Верой", 4), ("завтра", 2.5)] {
            let place = try self.place(of: word, in: written, times)
            XCTAssertTrue(place.isExact, word)
            XCTAssertEqual(place.seconds, moment - 0.2, accuracy: 0.001, word)
        }
    }

    /// A model that names only its phrases knows the first word of one that was moved. The rest of it is an estimate.
    func testAMovedPhraseIsNoMorePreciseThanBefore() throws {
        let spoken = "Сначала бюджет на год. Потом планы команды и отпуск.", written = "Потом планы команды и отпуск. Сначала бюджет на год."
        let times = TranscriptWordTimes(written, stored: "200 - - - 1000 - - - -", for: spoken, during: 0...32)
        for (word, seconds, isExact) in [("Потом", 11.8, true), ("планы", 11.8, false), ("отпуск", 11.8, false), ("Сначала", 1.8, true)] {
            XCTAssertEqual(try self.place(of: word, in: written, times), .init(seconds: seconds, isExact: isExact), word)
        }
        XCTAssertFalse(try self.place(of: "год", in: written, times).isExact)
    }

    /// Two hours of speech with a correction at each end cost no more than a moment, and no word loses its place.
    /// A model without times says only where the pieces of a long file begin, and all of them share common words.
    func testThePiecesOfALongFileStayApart() throws {
        let pieces = ["и вот мы начинаем", "и дальше мы идём", "и на этом мы закончили"]
        let heard = pieces.enumerated().map { Heard(text: $1, start: $0 == 0 ? nil : Double($0) * 1200) }
        let text = pieces.joined(separator: " "), stored = try XCTUnwrap(TranscriptWordTimes.stored(for: text, heard: heard))
        XCTAssertEqual(stored, "- - - - 120000 - - - 120000 - - - -")
        let times = TranscriptWordTimes(text, stored: stored, for: text, during: 0...3000)
        for (word, sound) in [("начинаем", 0.0...1200), ("дальше", 1200...2400), ("закончили", 2400...3000)] {
            let place = try self.place(of: word, in: text, times)
            XCTAssertTrue(sound.contains(place.seconds), "\(word): \(place)")
            XCTAssertFalse(place.isExact, word)
        }
        XCTAssertNil(TranscriptWordTimes.stored(for: pieces[0], heard: [heard[0]]), "Nothing is known")
    }

    /// A long text is compared piece by piece. A passage taken out where a piece ends lends its times to nobody.
    func testAPassageTakenOutOfALongTextLeavesTheOthersInPlace() throws {
        let words = (0..<505).map { "раньше\($0)" } + (0..<200).map { $0 % 10 == 0 ? "и" : "лишнее\($0)" } + (0..<60).map { $0 % 10 == 5 ? "и" : "потом\($0)" }
        let heard = words.enumerated().map { Heard(text: $1, start: Double($0) / 2) }, left = Array(heard.prefix(505) + heard.suffix(60))
        let spoken = words.joined(separator: " "), written = left.map(\.text).joined(separator: " ")
        let stored = try XCTUnwrap(TranscriptWordTimes.stored(for: spoken, heard: heard))
        XCTAssertEqual(TranscriptWordTimes.stored(stored, for: spoken, corrected: written), TranscriptWordTimes.stored(for: written, heard: left))
    }

    func testALongTextStaysInStep() throws {
        let words = (0..<18_000).map { "слово\($0 % 700)" }
        let spoken = words.joined(separator: " ")
        let heard = words.enumerated().map { Heard(text: $1, start: Double($0) * 0.4) }
        let started = Date()
        let stored = try XCTUnwrap(TranscriptWordTimes.stored(for: spoken, heard: heard))
        var corrected = words
        corrected[3] = "исправлено"
        corrected[17_990] = "и здесь тоже"
        let text = corrected.joined(separator: " ")
        let kept = TranscriptWordTimes.stored(stored, for: spoken, corrected: text)
        let times = TranscriptWordTimes(text, stored: kept, for: text, during: 0...7200)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        XCTAssertLessThan(stored.utf8.count, 60_000)
        var location = 0
        for (index, word) in corrected.enumerated() {
            let length = (word as NSString).length
            if index % 997 == 0 || [2, 3, 4, 17_990, 17_991, 17_999].contains(index) {
                let place = try XCTUnwrap(times.place(of: NSRange(location: location, length: length)))
                XCTAssertTrue(place.isExact, word)
                XCTAssertEqual(place.seconds, max(0, Double(index) * 0.4 - 0.2), accuracy: 0.011, "\(index)")
            }
            location += length + 1
        }
    }

    /// A paragraph of a meeting is stored word by word, and every word has its time. A line stored whole has only one.
    func testTheWordsOfAMeetingHaveTheirStoredTimes() throws {
        func paragraph(_ words: [(String, Double, Double)]) -> MeetingTranscriptExporter.DisplayParagraph {
            let speaker = UUID(), track = UUID()
            return .init(segments: words.map { text, start, end in
                .init(id: UUID(), start: .init(value: Int64(start * 1000), timescale: 1000), end: .init(value: Int64(end * 1000), timescale: 1000),
                      sourceTrackID: track, speakerID: speaker, text: text, revision: 0, status: .final, overlap: .none,
                      completeness: .complete, attributionState: .assigned)
            })
        }
        let spoken = paragraph([("«Привет", 61, 61.4), (",", 61.4, 61.5), ("Вера»", 61.5, 62), ("QuickBooks Online", 64, 65), ("готов.", 65, 66)])
        let times = MeetingTranscriptTextCorrection.wordTimes(of: spoken)
        XCTAssertEqual(spoken.text, "«Привет, Вера» QuickBooks Online готов.")
        for (word, moment) in [("Привет", 61.0), ("Вера", 61.5), ("QuickBooks", 64), ("готов", 65)] {
            let place = try self.place(of: word, in: spoken.text, times)
            XCTAssertTrue(place.isExact, word)
            XCTAssertEqual(place.seconds, moment - 0.2, accuracy: 0.001, word)
        }
        let line = paragraph([("Первое слово известно, а остальные только примерно", 10, 40)])
        let estimate = try self.place(of: "примерно", in: line.text, MeetingTranscriptTextCorrection.wordTimes(of: line))
        XCTAssertFalse(estimate.isExact)
        XCTAssertTrue((20...38).contains(estimate.seconds), "\(estimate)")
        XCTAssertEqual(try self.place(of: "Первое", in: line.text, MeetingTranscriptTextCorrection.wordTimes(of: line)), .init(seconds: 9.8, isExact: true))
    }
}
