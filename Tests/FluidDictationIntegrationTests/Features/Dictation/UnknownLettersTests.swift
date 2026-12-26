import FluidAudio
@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Parakeet writes "<unk>" for "ё", which its vocabulary does not have, and for quotation marks and dashes.
final class UnknownLettersTests: XCTestCase {
    private func assertReads(_ cases: KeyValuePairs<String, String>, line: UInt = #line) {
        for (written, expected) in cases { XCTAssertEqual(UnknownLetters.read(written), expected, written, line: line) }
    }

    func testRussianWordsGetTheirLetter() {
        self.assertReads([
            "Вот ещ<unk>.": "Вот ещё.", "вс<unk>": "всё", "у не<unk> сво<unk>, а не мо<unk>": "у неё своё, а не моё", "е<unk>": "её",
            "реб<unk>нок": "ребёнок", "пойд<unk>м, найд<unk>м": "пойдём, найдём", "ч<unk>рный": "чёрный", "ПРИ<unk>М": "ПРИЁМ",
            "<unk>-мо<unk>, ежик": "Ё-моё, ежик", "Вот <unk>лка": "Вот ёлка", "Да. <unk>лка": "Да. Ёлка", "ч<unk> там": "чё там",
            "бель<unk> и пить<unk>": "бельё и питьё", "Сердце <unk>кнуло": "Сердце ёкнуло",
        ])
    }

    func testQuotationMarksAndDashesAreLeftOutWithoutADoubleSpace() {
        self.assertReads([
            "меня<unk>, да": "меня, да", "<unk>Не надо": "Не надо", "<unk> Не надо": "Не надо", "он сказал <unk>Да<unk>.": "он сказал Да.",
            "слово <unk> слово": "слово слово", "слово <unk>, да": "слово, да", "вс<unk> <unk>Да": "всё Да", "<unk>": "",
            "10<unk>15 минут": "10-15 минут", "сказал <unk>не<unk>.": "сказал не.", "О<unk>Нил": "О’Нил",
        ])
    }

    func testOtherLanguagesNeverGetTheRussianLetter() {
        self.assertReads([
            "l<unk>ami": "l’ami", "I don<unk>t": "I don’t", "п<unk>ять": "п’ять", "він п<unk>є": "він п’є",
            "нічого<unk>, вс<unk> тут": "нічого, вс тут", "Hello <unk>world<unk>.": "Hello world.", "Moscow<unk>Berlin": "Moscow-Berlin", "a < b, <b>": "a < b, <b>",
        ])
    }

    func testALongTextWithoutSentencesIsReadAtOnce() {
        let text = String(repeating: "слово вс<unk> и ", count: 8000), began = ContinuousClock.now
        XCTAssertEqual(UnknownLetters.read(text), String(repeating: "слово всё и ", count: 8000))
        XCTAssertLessThan(ContinuousClock.now - began, .seconds(20), "The work grows with the text and not with its square")
    }

    // MARK: - What recognition gives

    /// The way the library gives a result: the text joined from the same pieces that have the times.
    private func result(_ tokens: [String]) -> ASRResult {
        let joined = tokens.joined().replacingOccurrences(of: "▁", with: " ").trimmingCharacters(in: .whitespaces)
        return ASRResult(text: joined, confidence: 0.9, duration: 4, processingTime: 0.1, tokenTimings: tokens.enumerated().map { index, token in
            TokenTiming(token: token, tokenId: token == "<unk>" ? 0 : index + 1, startTime: Double(index), endTime: Double(index) + 0.5, confidence: 0.8)
        }, ctcDetectedTerms: ["a"], ctcAppliedTerms: ["b"])
    }

    func testTextAndTimedWordsAgree() throws {
        let readable = FluidAudioProvider.readable(self.result(["▁Вот", "▁ещ", "<unk>", "▁реб", "<unk>", "нок", "▁меня", "<unk>", ",", "▁", "<unk>", "Не"]))
        XCTAssertEqual(readable.text, "Вот ещё ребёнок меня, Не")
        let words = FluidAudioProvider.makeWordTimings(from: try XCTUnwrap(readable.tokenTimings))
        XCTAssertEqual(words.map(\.text), readable.text.components(separatedBy: " "))
        XCTAssertEqual(words.map(\.start), [0, 1, 3, 6, 11])
        XCTAssertEqual(words[1].end, 2.5, "The letter belongs to the word and to its sound")
        XCTAssertEqual(readable.confidence, 0.9)
        XCTAssertEqual(readable.duration, 4)
        XCTAssertEqual(readable.ctcDetectedTerms, ["a"])
        XCTAssertEqual(readable.ctcAppliedTerms, ["b"])
    }

    func testAnOrdinaryResultStaysAsItCame() {
        let result = self.result(["▁Вот", "▁и", "▁все"]), readable = FluidAudioProvider.readable(result)
        XCTAssertEqual(readable.text, result.text)
        XCTAssertEqual(readable.tokenTimings?.map(\.token), result.tokenTimings?.map(\.token))
        XCTAssertNil(FluidAudioProvider.readable(ASRResult(text: "вс<unk>", confidence: 1, duration: 1, processingTime: 0)).tokenTimings)
    }

    /// Every update of the live text is made from all the tokens so far, so a word cut before or after its letter grows into itself.
    func testAWordCutBetweenLiveUpdatesNeverShowsTheMark() {
        let tokens = ["▁вс", "<unk>", "▁реб", "<unk>", "нок"]
        XCTAssertEqual((1...tokens.count).map { FluidAudioProvider.readable(self.result(Array(tokens.prefix($0)))).text },
                       ["вс", "всё", "всё реб", "всё реб", "всё ребёнок"])
    }

    // MARK: - What was saved before

    private func session(_ words: [String]) -> MeetingSession {
        let configuration = MeetingCaptureConfiguration(mode: .inRoom, title: "Synthetic", languageCode: "ru",
                                                        microphone: .init(captureDeviceID: "fixture", displayName: "Fixture"))
        var session = MeetingSession(configuration: configuration, startedAt: Date(timeIntervalSince1970: 0),
            timebase: .init(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil))
        session.state = .completed
        session.endedAt = Date(timeIntervalSince1970: 60)
        let track = UUID()
        session.audioTracks = [.init(id: track, kind: .microphone, sourceIdentifier: "synthetic", sourceDisplayName: "Synthetic", format: nil,
                                     timebase: session.timebase, health: .waiting, chunks: [])]
        session.transcriptSegments = words.enumerated().map { index, text in
            .init(id: UUID(), start: .init(value: Int64(index), timescale: 1), end: .init(value: Int64(index + 1), timescale: 1),
                  sourceTrackID: track, speakerID: nil, text: text, revision: 0, status: .final, overlap: .none, completeness: .complete)
        }
        return session
    }

    private func reopened(_ session: MeetingSession) throws -> MeetingSession {
        try JSONDecoder().decode(MeetingSession.self, from: JSONEncoder().encode(session))
    }

    func testASavedMeetingReadsWithoutTheMarkAndIsSavedAsItWas() throws {
        let written = self.session(["Вот", "ещ<unk>", "<unk>", "слово<unk>,", "да"])
        var session = try self.reopened(written)
        XCTAssertEqual(session.transcriptSegments.map(\.text), ["Вот", "ещё", "", "слово,", "да"])
        XCTAssertTrue(session.transcriptSegments.allSatisfy { $0.heardText == nil && $0.originalText == nil }, "Nobody corrected a word")
        XCTAssertEqual(MeetingTranscriptExporter.DisplayParagraph(segments: session.transcriptSegments).text, "Вот ещё слово, да")
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        XCTAssertEqual(try encoder.encode(session.transcriptSegments), try encoder.encode(written.transcriptSegments), "The file keeps what was recognized")
        XCTAssertEqual(session.asSaved.transcriptSegments.map(\.text), written.transcriptSegments.map(\.text))

        session.transcriptSegments[1].correctWords("еще")
        let again = try self.reopened(session)
        XCTAssertEqual(again.transcriptSegments[1].text, "еще", "A correction made by a person is saved as usual")
        XCTAssertEqual(again.transcriptSegments[1].heardText, "ещ<unk>", "Beside it stays what was recognized")
        session.transcriptSegments[1].correctWords("ещё")
        XCTAssertNil(session.transcriptSegments[1].heardText, "Taken back, the word is no longer a corrected one")
        XCTAssertEqual(try encoder.encode(session.transcriptSegments), try encoder.encode(written.transcriptSegments))
    }

    func testManualTextSurvivesReopeningWithAndWithoutTheOriginalWords() throws {
        var session = self.session(["первое", "второе", "ещ<unk>"])
        let edits = session.transcriptSegments.prefix(2).map {
            MeetingTranscriptTextEdit(segmentID: $0.id, text: "ещ<unk>", expectedRevision: $0.revision)
        }
        _ = try session.apply(edits, shownUnder: nil)
        session.transcriptSegments[0].originalText = nil // Removed by privacy cleanup.
        session.transcriptSegments[1].isUserTextEdited = nil // A correction from before the flag.
        session.transcriptSegments[2].isUserSpeakerAssigned = true
        session.transcriptSegments[2].isUserTextEdited = false
        session.transcriptSegments[2].revision += 1

        var reopened = try self.reopened(session)
        XCTAssertEqual(reopened.transcriptSegments.map(\.text), ["ещ<unk>", "ещ<unk>", "ещё"])
        XCTAssertEqual(reopened.asSaved.transcriptSegments.map(\.text), session.transcriptSegments.map(\.text))
        XCTAssertEqual(PichiMeetingSummaryInput.fingerprint(reopened), PichiMeetingSummaryInput.fingerprint(session))
        XCTAssertEqual(MeetingSummaryInput.contentFingerprint(for: reopened), MeetingSummaryInput.contentFingerprint(for: session))
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let saved = try encoder.encode(session.transcriptSegments)
        XCTAssertEqual(try encoder.encode(reopened.transcriptSegments), saved)

        for index in 0...1 { reopened.transcriptSegments[index].correctWords("ещё") }
        reopened = try self.reopened(reopened)
        for index in 0...1 {
            XCTAssertEqual(reopened.transcriptSegments[index].text, "ещё")
            XCTAssertEqual(reopened.transcriptSegments[index].heardText, "ещ<unk>")
            reopened.transcriptSegments[index].correctWords("ещ<unk>")
        }
        XCTAssertEqual(try encoder.encode(reopened.transcriptSegments), saved)
    }

    func testLegacyManualTextSurvivesRedactionWithoutKeepingTheOriginal() async throws {
        struct Passthrough: TranscriptTextRedacting {
            func redactWithSpans(_ text: String) async throws -> TranscriptTextRedaction { .init(text: text, spans: []) }
        }
        var written = self.session(["ещ<unk>", "ещ<unk>"])
        written.transcriptSegments[0].originalText = "Synthetic original"
        let source = try self.reopened(written)
        let cleaned = try await MeetingTranscriptPrivacyPolicy.redactedCopy(session: source, using: Passthrough())
        let again = try self.reopened(cleaned)
        XCTAssertEqual(again.transcriptSegments.map(\.text), ["ещ<unk>", "ещё"])
        XCTAssertEqual(again.transcriptSegments.map(\.isUserTextEdited), [true, nil])
        XCTAssertTrue(again.transcriptSegments.allSatisfy { $0.originalText == nil && $0.heardText == nil })
    }

    func testCorrectedLiteralMarkSurvivesPrivacyCleanupWithoutRetainingTheWord() throws {
        var session = try self.reopened(self.session(["ещ<unk>", "исходное", "слово", "ещ<unk>"]))
        session.transcriptSegments[0].correctWords("<unk>")
        session.transcriptSegments[1].correctWords("исправление")
        session.transcriptSegments[2].correctWords("%")
        session = try self.reopened(session)
        XCTAssertEqual(session.transcriptSegments[0].text, "<unk>")
        XCTAssertEqual(session.transcriptSegments[0].readableHeardText?.wrappedValue, "ещё")
        for index in session.transcriptSegments.indices { session.transcriptSegments[index].forgetHeardText() }
        let clean = try self.reopened(session)
        XCTAssertEqual(clean.transcriptSegments.map(\.text), ["<unk>", "исправление", "%", "ещё"])
        XCTAssertEqual(clean.transcriptSegments.map(\.heardText), ["", nil, "", nil])
    }

    func testASavedSummaryStaysValidAndItsQuotationIsReadable() throws {
        let written = self.session(["Вот", "ещ<unk>", "слово<unk>."]), session = try self.reopened(written)
        XCTAssertEqual(PichiMeetingSummaryInput.fingerprint(session), PichiMeetingSummaryInput.fingerprint(written))
        XCTAssertEqual(MeetingSummaryInput.contentFingerprint(for: session), MeetingSummaryInput.contentFingerprint(for: written))
        let evidence = PichiMeetingSummaryEvidence(segmentID: written.transcriptSegments[1].id, quote: "ещ<unk>")
        let document = PichiMeetingSummaryDocument(summary: [.init(text: "Слово.", evidence: [evidence])], decisions: [], actions: [], openQuestions: [])
        let artifact = PichiMeetingSummaryArtifact(version: 6, transcriptHash: PichiMeetingSummaryInput.fingerprint(written),
                                                   configurationIdentity: "fixture", generatedAt: Date(), document: document)
        let stored = try JSONDecoder().decode(PichiMeetingSummaryArtifact.self, from: JSONEncoder().encode(artifact))
        XCTAssertEqual(try stored.validated(for: session).document.summary.first?.evidence.first?.quote, "ещё")
    }

    func testASavedWordGetsACapitalLetterOnlyWhereTheTextShowsASentence() throws {
        let session = try self.reopened(self.session(["Вот", "<unk>лка", "<unk>лка стоит."]))
        XCTAssertEqual(session.transcriptSegments.map(\.text), ["Вот", "ёлка", "Ёлка стоит."])
    }

    func testATaskKeepsTheNameThatWasCopiedFromTheSavedText() throws {
        let written = self.session(["Арт<unk>м", "сделает", "отч<unk>т."]), session = try self.reopened(written)
        let evidence = PichiMeetingSummaryEvidence(segmentID: written.transcriptSegments[0].id, quote: "Арт<unk>м сделает отч<unk>т.")
        let task = PichiMeetingSummaryItem(text: "Сделать отч<unk>т", evidence: [evidence], owner: "Арт<unk>м")
        let document = PichiMeetingSummaryDocument(summary: [.init(text: "Отчёт.", evidence: [evidence])], decisions: [], actions: [task], openQuestions: [])
        let artifact = PichiMeetingSummaryArtifact(version: 6, transcriptHash: PichiMeetingSummaryInput.fingerprint(written),
                                                   configurationIdentity: "fixture", generatedAt: Date(), document: document)
        let stored = try JSONDecoder().decode(PichiMeetingSummaryArtifact.self, from: JSONEncoder().encode(artifact))
        let shown = try XCTUnwrap(stored.validated(for: session).document.actions.first)
        XCTAssertEqual([shown.text, shown.owner, shown.evidence.first?.quote], ["Сделать отчёт", "Артём", "Артём сделает отчёт."])
    }

    func testARedactedMeetingCanStillBePublishedAndIsTheSameRevision() throws {
        var written = self.session(["Вот", "ещ<unk>"])
        written.piiRedactionEnabled = true
        written.transcriptIsComplete = true
        let session = try self.reopened(written)
        XCTAssertEqual(try PichiProtectedPublicationSource.localFingerprint(for: session), try PichiProtectedPublicationSource.localFingerprint(for: written))
        let text = String(decoding: try PichiProtectedPublicationSource.prepare(for: session).transcriptBytes, as: UTF8.self)
        XCTAssertTrue(text.contains("ещё"), text)
        XCTAssertFalse(text.contains("unk"), text)
    }
}
