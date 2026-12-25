import CoreMedia
@testable import FluidVoice_Debug
import XCTest

/// Dictionary words in a recording: restored while it is processed, and corrected by the person later.
@MainActor
final class MeetingWordCorrectionTests: XCTestCase {
    // MARK: - While a recording is processed

    func testProcessingRestoresDictionaryWordsAndKeepsWhatWasHeard() async throws {
        let rows = self.rows(["Пьёт", "при", "габалин", "и", "амлодепин."])
        let result = try await self.published(rows, words: ["прегабалин", "амлодипин"])
        XCTAssertEqual(MeetingTranscriptExporter.DisplayParagraph(segments: result).text, "Пьёт прегабалин и амлодипин.")
        XCTAssertEqual(result.map(\.heardText), [nil, "при", "габалин", nil, "амлодепин."])
        var expected = rows
        for row in expected.indices { (expected[row].text, expected[row].heardText) = (result[row].text, result[row].heardText) }
        XCTAssertEqual(result, expected, "Times, speakers, identity and manual marks belong to the recording")
    }

    func testProcessingWithoutADictionaryKeepsEveryRow() async throws {
        let rows = self.rows(["Пьёт", "при", "габалин"])
        let untouched = try await self.published(rows, words: nil)
        XCTAssertEqual(untouched, rows)
        let nothingFound = try await self.published(rows, words: ["амлодипин"])
        XCTAssertEqual(nothingFound, rows)
    }

    func testProcessingNeverRewritesWhatThePersonTyped() async throws {
        var rows = self.rows(["амлодепин", "амлодепин"])
        rows[0].originalText = "другое"
        rows[0].isUserTextEdited = true
        let result = try await self.published(rows, words: ["амлодипин"])
        XCTAssertEqual(result.map(\.text), ["амлодепин", "амлодипин"])
    }

    /// Processing corrects a recording turn by turn, and a pause ends a turn. Reading joins the turns again.
    func testAWordSplitBeforeAPauseIsReadWithItsSpace() async throws {
        let rows = self.rows(["Пьёт", "при", "габалин", "утром", "и", "вечером."], pauses: [3: 3.8])
        for redactor in [nil, SecretRedactor(secret: "Ефремцев")] {
            let result = try await self.published(rows, words: ["прегабалин"], redactor: redactor)
            XCTAssertEqual(result.map(\.text), ["Пьёт", "прегабалин", "", "утром", "и", "вечером."])
            XCTAssertEqual(self.reading(self.session(result)).map(\.text), ["Пьёт прегабалин утром и вечером."])
        }
    }

    /// A short answer does not tell its language, the recording around it does.
    func testTheDictionarySeesAllTurnsOfARecordingAtOnce() async throws {
        let rows = self.rows(["Что", "принимаете?", "Омепразол."], pauses: [2: 3.8])
        let result = try await MeetingProcessingPipeline.normalizedPublicationSegments(
            rows, speakers: [], session: self.session(rows), coverageGaps: [], configuration: .init(languageCode: "auto"),
            redactor: nil, privacyIdentity: nil, correctingWords: { turns, language in
                [nil, ["\(language): " + turns.map(\.text).joined(separator: " | ")]]
            }
        )
        XCTAssertEqual(result.map(\.text), ["Что", "принимаете?", "auto: Что принимаете? | Омепразол."])
        XCTAssertEqual(result.map(\.heardText), [nil, nil, "Омепразол."])
    }

    func testCleanupHidesARestoredNameAndForgetsHowItWasHeard() async throws {
        let redactor = SecretRedactor(secret: "Ефремцев")
        let result = try await self.published(self.rows(["Звонил", "Эфрем", "цев", "вчера"]), words: ["Ефремцев"], redactor: redactor)
        XCTAssertEqual(self.reading(self.session(result)).map(\.text), ["Звонил [PRIVATE] вчера"])
        // Only the fact that the emptied row held a word is left.
        XCTAssertEqual(result.map(\.heardText), [nil, nil, "", nil])
    }

    private func published(
        _ rows: [MeetingTranscriptSegment], words: [String]?, redactor: SecretRedactor? = nil
    ) async throws -> [MeetingTranscriptSegment] {
        var session = self.session(rows)
        session.piiRedactionEnabled = redactor != nil
        let corrector = words.map { WordDictionaryCorrector(words: $0.map { .init(text: $0) }) }
        let correctingWords: MeetingProcessingPipeline.WordCorrection? = corrector.map { corrector in
            { turns, language in
                XCTAssertEqual(language, "ru")
                return turns.map { turn in
                    let corrections = corrector.corrections(in: turn.text)
                    return corrections.isEmpty ? nil : WordRowEdits.rows(turn.rows, readAs: turn.text, applying: corrections)
                }
            }
        }
        return try await MeetingProcessingPipeline.normalizedPublicationSegments(
            rows, speakers: [], session: session, coverageGaps: [], configuration: .init(languageCode: "ru"),
            redactor: redactor, privacyIdentity: redactor?.checkpointIdentity, correctingWords: correctingWords
        )
    }

    // MARK: - In a saved recording

    func testAWordCorrectedInSeveralPlacesIsOneSaveAndOneUndo() async throws {
        let (coordinator, store, session) = try await self.saved(self.rows(["Пьёт", "при", "габалин", "утром,", "при", "габалин", "вечером."]))
        let corrected = try await coordinator.correctTranscriptWords(
            sessionID: session.id, edits: self.edits(session, [1: "прегабалин", 2: "", 4: "прегабалин", 5: ""])
        )
        XCTAssertEqual(MeetingTranscriptExporter.DisplayParagraph(segments: corrected.transcriptSegments).text, "Пьёт прегабалин утром, прегабалин вечером.")
        XCTAssertEqual(corrected.transcriptSegments.map(\.heardText), [nil, "при", "габалин", nil, "при", "габалин", nil])
        var expected = session
        for row in expected.transcriptSegments.indices {
            expected.transcriptSegments[row].text = corrected.transcriptSegments[row].text
            expected.transcriptSegments[row].heardText = corrected.transcriptSegments[row].heardText
        }
        expected.updatedAt = corrected.updatedAt
        XCTAssertEqual(corrected, expected, "A dictionary word leaves no trace of manual editing")
        let saves = await store.savedEventCounts.count
        XCTAssertEqual(saves, 1)
        let reloaded = try await store.load(id: session.id)
        XCTAssertEqual(reloaded?.transcriptSegments, corrected.transcriptSegments)
        let summary = MeetingSavedSummary(
            transcriptHash: MeetingSummaryInput.contentFingerprint(for: session), modelID: "synthetic", text: "Synthetic",
            transcriptHashVersion: MeetingSavedSummary.currentTranscriptHashVersion
        )
        XCTAssertTrue(summary.isOutdated(for: corrected), "A summary written before the correction says so")

        let undone = try await coordinator.undoTranscriptCorrection(
            sessionID: session.id, expectedCorrection: coordinator.latestCorrectionID(sessionID: session.id)
        )
        XCTAssertEqual(undone.transcriptSegments, session.transcriptSegments)
        XCTAssertFalse(summary.isOutdated(for: undone), "And is current again without it")
        XCTAssertFalse(coordinator.canUndoCorrection(sessionID: session.id))
        XCTAssertNil(coordinator.latestCorrectionID(sessionID: session.id))
    }

    /// Paragraphs, names and captions come from the evidence of every row. A corrected word, even one that
    /// moved into the previous row, must not split a paragraph or move words to another person.
    func testACorrectionMovesNoParagraphAndNoSpeaker() async throws {
        let anna = self.speaker("Анна"), boris = self.speaker("Борис")
        var rows = self.rows(["Пьёт", "при", "габалин", "утром.", "А", "нура", "фен?", "Да,", "нура", "фен."])
        for row in rows.indices {
            let speaker = row < 4 ? anna.id : row < 7 ? boris.id : anna.id
            // The word before each change of voice has no voice of its own.
            rows[row].speakerID = row == 3 || row == 6 ? nil : speaker
            rows[row].attributionState = row == 3 || row == 6 ? .unassigned : .assigned
        }
        let (coordinator, _, session) = try await self.saved(rows, speakers: [anna, boris])
        let corrected = try await coordinator.correctTranscriptWords(
            sessionID: session.id, edits: self.edits(session, [1: "прегабалин", 2: "", 5: "нурофен?", 6: "", 8: "нурофен.", 9: ""])
        )
        func reading(_ session: MeetingSession) -> [[String]] {
            MeetingTranscriptExporter.displayParagraphs(for: session.transcriptSegments, in: session, language: .english).map { paragraph in
                let names = Dictionary(uniqueKeysWithValues: session.speakers.map { ($0.id, $0.displayName) })
                return [
                    paragraph.id.uuidString,
                    "\(paragraph.segments.count)",
                    "\(paragraph.showsSpeakerLabel)",
                    MeetingTranscriptExporter.speakerLabel(for: paragraph, in: session, speakerNames: names),
                ]
            }
        }
        XCTAssertEqual(reading(corrected), reading(session))
        XCTAssertGreaterThan(reading(session).count, 1, "The fixture has more than one voice")
    }

    /// A reply may have one word with a voice of its own. When that word moves into the row before it, the
    /// reply has to stay with the person who gave it.
    func testACorrectedReplyStaysWithItsPerson() async throws {
        var rows = self.rows(["Что", "вы", "принимаете?", "При", "габалин.", "Понятно,", "спасибо."])
        let epoch = MeetingAnalysisEpochID(trackID: rows[0].sourceTrackID, ordinal: 0)
        let speakers = ["Анна", "Борис"].map { self.speaker($0, cluster: "\(epoch):\($0)") }
        for row in rows.indices {
            let speaker = speakers[row == 3 || row == 4 ? 1 : 0]
            rows[row].speakerID = speaker.id
            rows[row].attributionState = .assigned
            rows[row].nativeSpeakerAssignment = row == 3 ? .unassigned : .assigned(.init(analysisEpochID: epoch, label: speaker.displayName))
        }
        rows[3].speakerAttribution = .init(readingParticipant: speakers[1].id, source: rows[3], policy: .standard)
        for redactor in [nil, SecretRedactor(secret: "Ефремцев")] {
            let (coordinator, _, session) = try await self.saved(rows, speakers: speakers, redactor: redactor)
            XCTAssertEqual(self.reading(session).map(\.text), ["Что вы принимаете?", "При габалин.", "Понятно, спасибо."])
            var corrected = try await coordinator.correctTranscriptWords(sessionID: session.id, edits: self.edits(session, [3: "Прегабалин.", 4: ""]))
            XCTAssertEqual(self.reading(corrected).map(\.text), ["Что вы принимаете?", "Прегабалин.", "Понятно, спасибо."])
            XCTAssertEqual(self.reading(corrected).map { $0.segments.map(\.id) }, self.reading(session).map { $0.segments.map(\.id) })
            try corrected.mergeSpeakers(speakers[1].id, into: speakers[0].id)
            XCTAssertEqual(self.reading(corrected).map(\.text), ["Что вы принимаете? Прегабалин. Понятно, спасибо."])
        }
    }

    /// A long phrase, or words with a pause between them, leave rows without words. All of them have to stay in
    /// the paragraph, or the phrase could never be put back whole.
    func testAPhraseWrittenAsOneWordStaysInItsParagraph() async throws {
        let long = ["Был"] + (1...13).map { "слово\($0)" } + ["там."]
        for (rows, corrected, expected) in [
            (self.rows(long), Array(1...13), "Был Имя там."),
            (self.rows(["Звонила", "Анна", "Сергевна", "вчера."], pauses: [2: 1.3]), [1, 2], "Звонила Имя вчера."),
            // The mark of a sentence may be a row of its own.
            (self.rows(["Звонила", "Анна", "Сергевна", "?"], pauses: [2: 1.3]), [1, 2], "Звонила Имя?"),
        ] {
            let (coordinator, _, session) = try await self.saved(rows)
            let texts = Dictionary(uniqueKeysWithValues: corrected.map { ($0, $0 == corrected.first ? "Имя" : "") })
            let result = try await coordinator.correctTranscriptWords(sessionID: session.id, edits: self.edits(session, texts))
            XCTAssertEqual(self.reading(result).map { $0.segments.map(\.id) }, [rows.map(\.id)])
            XCTAssertEqual(self.reading(result).map(\.text), [expected])
        }
    }

    func testAWholeRowIsNotRewrittenFromAnOldScreen() async throws {
        let (coordinator, _, session) = try await self.saved(self.rows(["Пьёт", "амлодепин."]))
        let opened = session.transcriptSegments[1]
        let corrected = try await coordinator.correctTranscriptWords(sessionID: session.id, edits: self.edits(session, [1: "амлодипин."]))
        do {
            _ = try await coordinator.editTranscriptText(
                sessionID: session.id, segmentID: opened.id, text: "амлодепин утром.", expectedRevision: opened.revision, expectedText: opened.text
            )
            XCTFail("The word was corrected after the editor opened")
        } catch let error as MeetingDomainError { XCTAssertEqual(error, .staleTranscriptEdit) }
        let current = corrected.transcriptSegments[1]
        let saved = try await coordinator.editTranscriptText(
            sessionID: session.id, segmentID: current.id, text: "амлодипин утром.", expectedRevision: current.revision, expectedText: current.text
        )
        XCTAssertEqual(saved.transcriptSegments[1].text, "амлодипин утром.")
    }

    func testOneOutdatedRowStopsTheWholeCorrection() async throws {
        let (coordinator, store, session) = try await self.saved(self.rows(["амлодепин", "амлодепин"]))
        let good = self.edits(session, [0: "амлодипин"])[0]
        for (edit, expected) in [
            (MeetingTranscriptWordEdit(segmentID: session.transcriptSegments[1].id, expectedText: "другое", text: "амлодипин"), MeetingDomainError.staleTranscriptEdit),
            (.init(segmentID: UUID(), expectedText: "амлодепин", text: "амлодипин"), .segmentNotFound),
        ] {
            do {
                _ = try await coordinator.correctTranscriptWords(sessionID: session.id, edits: [good, edit])
                XCTFail("\(expected) must stop the correction")
            } catch let error as MeetingDomainError { XCTAssertEqual(error, expected) }
        }
        do {
            _ = try await coordinator.correctTranscriptWords(sessionID: session.id, edits: self.edits(session, [0: "", 1: " "]))
            XCTFail("A correction must not erase speech")
        } catch let error as MeetingDomainError { XCTAssertEqual(error, .emptyTranscriptText) }
        _ = try await coordinator.correctTranscriptWords(sessionID: session.id, edits: self.edits(session, [0: "амлодепин"]))
        let reloaded = try await store.load(id: session.id)
        XCTAssertEqual(reloaded, session)
        XCTAssertFalse(coordinator.canUndoCorrection(sessionID: session.id))
    }

    func testReturningToTheHeardWordForgetsTheCorrection() async throws {
        let (coordinator, _, session) = try await self.saved(self.rows(["амлодепин"]))
        let first = try await coordinator.correctTranscriptWords(sessionID: session.id, edits: self.edits(session, [0: "амлодипин"]))
        let second = try await coordinator.correctTranscriptWords(sessionID: session.id, edits: self.edits(first, [0: "Амлодипин"]))
        XCTAssertEqual(second.transcriptSegments[0].heardText, "амлодепин", "The second correction still knows what was heard")
        let restored = try await coordinator.correctTranscriptWords(sessionID: session.id, edits: self.edits(second, [0: "амлодепин"]))
        XCTAssertEqual(restored.transcriptSegments, session.transcriptSegments)
    }

    func testRewritingAWholeRowKeepsWhatWasFirstHeard() async throws {
        let (coordinator, _, session) = try await self.saved(self.rows(["Пьёт", "амлодепин."]))
        let corrected = try await coordinator.correctTranscriptWords(sessionID: session.id, edits: self.edits(session, [1: "амлодипин."]))
        let row = corrected.transcriptSegments[1]
        let rewritten = try await coordinator.editTranscriptText(
            sessionID: session.id, segmentID: row.id, text: "нурофен.", expectedRevision: row.revision
        )
        XCTAssertEqual(rewritten.transcriptSegments[1].text, "нурофен.")
        XCTAssertEqual(rewritten.transcriptSegments[1].originalText, "амлодепин.")
        XCTAssertNil(rewritten.transcriptSegments[1].heardText)
        let undone = try await coordinator.undoTranscriptCorrection(sessionID: session.id)
        XCTAssertEqual(undone.transcriptSegments, corrected.transcriptSegments)
        // A phrase typed in the transcript is stored word by word, by the same rules.
        let typed = try await coordinator.editTranscriptTexts(
            sessionID: session.id, edits: [.init(segmentID: row.id, text: "нурофен.", expectedRevision: row.revision)]
        )
        XCTAssertEqual(typed.transcriptSegments, rewritten.transcriptSegments)
        let undoneAgain = try await coordinator.undoTranscriptCorrection(sessionID: session.id)
        XCTAssertEqual(undoneAgain.transcriptSegments, corrected.transcriptSegments)
    }

    func testUndoTakesBackOnlyTheCorrectionItWasOfferedFor() async throws {
        let (coordinator, store, session) = try await self.saved(self.rows(["амлодепин", "метфармин"]))
        _ = try await coordinator.correctTranscriptWords(sessionID: session.id, edits: self.edits(session, [0: "амлодипин"]))
        let first = try XCTUnwrap(coordinator.latestCorrectionID(sessionID: session.id))
        _ = try await coordinator.renameSession(sessionID: session.id, to: "Приём")
        let second = try await coordinator.correctTranscriptWords(sessionID: session.id, edits: self.edits(session, [1: "метформин"]))
        do {
            _ = try await coordinator.undoTranscriptCorrection(sessionID: session.id, expectedCorrection: first)
            XCTFail("A newer correction is on top")
        } catch let error as MeetingCoordinatorError { XCTAssertEqual(error, .noCorrectionToUndo) }
        let reloaded = try await store.load(id: session.id)
        XCTAssertEqual(reloaded?.transcriptSegments, second.transcriptSegments)
    }

    func testAFailedSaveKeepsTheRecordingAndAllowsAnotherTry() async throws {
        let (coordinator, store, session) = try await self.saved(self.rows(["амлодепин"]))
        await store.throwOnNextSave()
        do {
            _ = try await coordinator.correctTranscriptWords(sessionID: session.id, edits: self.edits(session, [0: "амлодипин"]))
            XCTFail("The save failure must reach the caller")
        } catch {}
        let reloaded = try await store.load(id: session.id)
        XCTAssertEqual(reloaded, session)
        XCTAssertNil(coordinator.latestCorrectionID(sessionID: session.id))
        let corrected = try await coordinator.correctTranscriptWords(sessionID: session.id, edits: self.edits(session, [0: "амлодипин"]))
        XCTAssertEqual(corrected.transcriptSegments[0].text, "амлодипин")
    }

    /// Cleanup of a long recording takes as long as reading all of it, so a corrected word is checked with
    /// its neighbours only. It is still checked: a word the person types may be somebody's name.
    func testCleanupChecksTheCorrectedRowsWithTheirNeighbours() async throws {
        let long = String(repeating: "слово ", count: 200)
        let (first, second) = ("Далеко \(long)", "Рядом \(long)")
        let redactor = SecretRedactor(secret: "Ефремцев")
        let (coordinator, _, session) = try await self.saved(
            self.rows([first, second, "звонил", "Эфремцев", "вчера.", second, "Ефремцев остался с прошлого раза"]), redactor: redactor
        )
        let corrected = try await coordinator.correctTranscriptWords(sessionID: session.id, edits: self.edits(session, [3: "Ефремцев"]))
        XCTAssertEqual(corrected.transcriptSegments[3].text, "[PRIVATE]")
        XCTAssertEqual(corrected.transcriptSegments[3].containsPrivacyReplacement, true)
        XCTAssertNil(corrected.transcriptSegments[3].heardText, "What was heard is private too")
        for row in session.transcriptSegments.indices where row != 3 {
            XCTAssertEqual(corrected.transcriptSegments[row], session.transcriptSegments[row], "Row \(row) was not corrected")
        }
        let read = redactor.inputs.joined()
        XCTAssertTrue(read.contains("звонил") && read.contains("вчера") && read.contains("Рядом"))
        XCTAssertFalse(read.contains("Далеко"), "The rest of the recording is not read again")

        redactor.inputs = []
        let undone = try await coordinator.undoTranscriptCorrection(sessionID: session.id)
        XCTAssertEqual(undone.transcriptSegments, session.transcriptSegments)
        XCTAssertFalse(redactor.inputs.joined().contains("Далеко"))
    }

    /// Six characters a row with its space, so 171 rows on each side fill the 1,024 characters of context.
    func testCleanupReadsNoMoreThanTheContextOnEachSide() async throws {
        let words = (0..<1000).map { String(format: "s%04d", $0) }
        for (row, expected) in [(500, 329...671), (0, 0...171), (999, 828...999)] {
            let redactor = SecretRedactor(secret: "Ефремцев")
            let (coordinator, _, session) = try await self.saved(self.rows(words), redactor: redactor)
            _ = try await coordinator.correctTranscriptWords(sessionID: session.id, edits: self.edits(session, [row: "новое"]))
            let read = redactor.inputs.joined(separator: " ")
            XCTAssertEqual(words.indices.filter { read.contains(words[$0]) }, expected.filter { $0 != row }, "Row \(row)")
        }
    }

    /// Between two distant corrections lies speech that is not read again. The words on its two sides were never said together.
    func testCleanupReadsDistantCorrectionsApart() async throws {
        var words = (0..<1000).map { String(format: "s%04d", $0) }
        let first = 100, second = 900
        // The last row read after the first correction and the first one read before the second.
        (words[first + 171], words[second - 171]) = ("альфа", "бета")
        let redactor = SecretRedactor(secret: "альфа бета")
        let (coordinator, _, session) = try await self.saved(self.rows(words), redactor: redactor)
        let corrected = try await coordinator.correctTranscriptWords(
            sessionID: session.id, edits: self.edits(session, [first: "новое", second: "новое"])
        )
        (words[first], words[second]) = ("новое", "новое")
        XCTAssertEqual(corrected.transcriptSegments.map(\.text), words)
        XCTAssertTrue(redactor.inputs.contains { $0.contains("альфа") } && redactor.inputs.contains { $0.contains("бета") }, "Both sides were read")
    }

    func testCleanupKeepsNoHeardWordsAndReadsTheEmptiedRowAsBefore() async throws {
        let (coordinator, _, session) = try await self.saved(
            self.rows(["Пьёт", "при", "габалин", "утромм", "и", "вечером."]), redactor: SecretRedactor(secret: "Ефремцев")
        )
        let first = try await coordinator.correctTranscriptWords(sessionID: session.id, edits: self.edits(session, [1: "прегабалин", 2: ""]))
        XCTAssertEqual(first.transcriptSegments.map(\.heardText), [nil, nil, "", nil, nil, nil])
        XCTAssertEqual(self.reading(first).map(\.text), ["Пьёт прегабалин утромм и вечером."])
        let second = try await coordinator.correctTranscriptWords(sessionID: session.id, edits: self.edits(first, [2: "", 3: "утром"]))
        XCTAssertEqual(second.transcriptSegments.map(\.heardText), [nil, nil, "", nil, nil, nil])
        XCTAssertEqual(self.reading(second).map(\.text), ["Пьёт прегабалин утром и вечером."])
        _ = try await coordinator.undoTranscriptCorrection(sessionID: session.id)
        let undone = try await coordinator.undoTranscriptCorrection(sessionID: session.id)
        XCTAssertEqual(undone.transcriptSegments, session.transcriptSegments)
    }

    /// A row that holds only a sign is speech when a word was heard there, and stays on the page.
    func testCleanupKeepsAWordThatBecameASign() async throws {
        for redactor in [nil, SecretRedactor(secret: "Ефремцев")] {
            let (coordinator, _, session) = try await self.saved(self.rows(["Скидка", "пять", "процентов", "сегодня."]), redactor: redactor)
            let sign = try await coordinator.correctTranscriptWords(sessionID: session.id, edits: self.edits(session, [2: "%"]))
            XCTAssertEqual(self.reading(sign).map(\.text), ["Скидка пять % сегодня."])
            let joined = try await coordinator.correctTranscriptWords(sessionID: session.id, edits: self.edits(sign, [1: "5%", 2: ""]))
            XCTAssertEqual(self.reading(joined).map(\.text), ["Скидка 5% сегодня."])
            XCTAssertEqual(joined.transcriptSegments[2].heardText, redactor == nil ? "процентов" : "")
            _ = try await coordinator.undoTranscriptCorrection(sessionID: session.id)
            let word = try await coordinator.correctTranscriptWords(sessionID: session.id, edits: self.edits(sign, [2: "процента"]))
            XCTAssertEqual(self.reading(word).map(\.text), ["Скидка пять процента сегодня."])
        }
    }

    /// The model wrote only a part of the number, so nothing looked private until the person corrected it.
    func testCleanupHidesAWholeNumberThatACorrectionCompletes() async throws {
        let redactor = SecretRedactor(secret: "8 916 123 45 67")
        let (coordinator, store, session) = try await self.saved(
            self.rows(["Звони", "8", "916", "123", "45", "шестсемь", "вечером."]), redactor: redactor
        )
        let corrected = try await coordinator.correctTranscriptWords(sessionID: session.id, edits: self.edits(session, [5: "67"]))
        XCTAssertEqual(corrected.transcriptSegments.map(\.text), ["Звони"] + Array(repeating: "[PRIVATE]", count: 5) + ["вечером."])
        XCTAssertEqual(corrected.transcriptSegments.map { $0.containsPrivacyReplacement == true }, [false, true, true, true, true, true, false])
        let reloaded = try await store.load(id: session.id)
        XCTAssertEqual(reloaded?.transcriptSegments, corrected.transcriptSegments)
        let undone = try await coordinator.undoTranscriptCorrection(sessionID: session.id)
        XCTAssertEqual(undone.transcriptSegments, session.transcriptSegments, "One undo returns every row the correction changed")
    }

    // MARK: - Fixture

    private func saved(
        _ rows: [MeetingTranscriptSegment], speakers: [MeetingSessionSpeaker] = [], redactor: SecretRedactor? = nil
    ) async throws -> (MeetingSessionCoordinator, GatedThrowingSaveStore, MeetingSession) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MeetingWordCorrectionTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let store = GatedThrowingSaveStore(inner: MeetingSessionStore(rootDirectory: directory), recorder: EventRecorder())
        var session = self.session(rows)
        session.speakers = speakers
        session.piiRedactionEnabled = redactor != nil
        try await store.create(session)
        let coordinator = MeetingSessionCoordinator(
            store: store, capture: StubCaptureController(), processing: StubProcessingController(), audioArbiter: StubArbiter(), redactorProvider: { redactor }
        )
        let loaded = try await store.load(id: session.id)
        return try (coordinator, store, XCTUnwrap(loaded))
    }

    private func speaker(_ name: String, cluster: String? = nil) -> MeetingSessionSpeaker {
        .init(id: UUID(), displayName: name, diarizationClusterID: cluster ?? name, trackKind: .microphone, isLocalUser: false, identityCandidates: [])
    }

    private func reading(_ session: MeetingSession) -> [MeetingTranscriptExporter.DisplayParagraph] {
        MeetingTranscriptExporter.displayParagraphs(for: session.transcriptSegments, in: session, language: .english)
    }

    private func edits(_ session: MeetingSession, _ texts: [Int: String]) -> [MeetingTranscriptWordEdit] {
        texts.sorted { $0.key < $1.key }.map { row, text in
            .init(segmentID: session.transcriptSegments[row].id, expectedText: session.transcriptSegments[row].text, text: text)
        }
    }

    private func session(_ rows: [MeetingTranscriptSegment]) -> MeetingSession {
        var session = MeetingSession(
            configuration: .init(
                mode: .inRoom,
                title: "Synthetic words",
                languageCode: "ru",
                microphone: .init(captureDeviceID: "synthetic", displayName: "Synthetic"),
                audioStorageMode: .memoryOnly
            ),
            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            timebase: .init(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil)
        )
        session.state = .completed
        session.endedAt = session.startedAt.addingTimeInterval(60)
        session.transcriptIsComplete = true
        session.transcriptSegments = rows
        // The store keeps a finished recording only with its microphone track.
        session.audioTracks = [.init(
            id: rows[0].sourceTrackID, kind: .microphone, sourceIdentifier: "synthetic", sourceDisplayName: "Synthetic",
            format: nil, timebase: session.timebase, health: .waiting, chunks: []
        )]
        return session
    }

    /// One row per word, as the speech models that time every word store them. A pause comes before its row.
    private func rows(_ texts: [String], pauses: [Int: Double] = [:]) -> [MeetingTranscriptSegment] {
        let track = UUID()
        return texts.enumerated().map { place, text in
            let start = place * 400 + Int(pauses.filter { $0.key <= place }.values.reduce(0, +) * 1000)
            var row = MeetingTranscriptSegment(
                id: UUID(), start: .init(value: Int64(start), timescale: 1000), end: .init(value: Int64(start + 300), timescale: 1000),
                sourceTrackID: track, speakerID: nil, text: text, revision: 0, status: .final, overlap: .none, completeness: .complete
            )
            row.nativePrecision = .word
            row.nativeUnitID = "synthetic:\(place)"
            row.nativeTiming = .init(start: row.start.seconds, end: row.end.seconds)
            row.nativeSpeakerAssignment = .unassigned
            return row
        }
    }
}

@MainActor
private final class SecretRedactor: TranscriptTextRedacting {
    private let secret: String
    var inputs: [String] = []

    init(secret: String) { self.secret = secret }

    @MainActor func redactWithSpans(_ text: String) async throws -> TranscriptTextRedaction {
        self.inputs.append(text)
        var result = text as NSString, spans: [TranscriptRedactedSpan] = [], start = 0
        while true {
            let range = result.range(of: self.secret, range: NSRange(location: start, length: result.length - start))
            guard range.location != NSNotFound else { break }
            start = range.location + range.length
            spans.append(.init(range: range, replacement: "[PRIVATE]"))
        }
        for span in spans.reversed() { result = result.replacingCharacters(in: span.range, with: span.replacement) as NSString }
        return .init(text: result as String, spans: spans)
    }
}

private final class StubCaptureController: MeetingCaptureControlling, @unchecked Sendable {
    func preflightPermissions() async throws {}

    func start(
        session: MeetingSession,
        configuration: MeetingCaptureConfiguration,
        sessionDirectory: URL,
        eventHandler: @escaping @Sendable (MeetingCaptureEvent) -> Void,
        liveAudioHandler: (@Sendable (MeetingAudioTrackKind, CMSampleBuffer) -> Void)?
    ) async throws -> MeetingCaptureStartResult {
        throw CancellationError()
    }

    func stop(sessionID: MeetingSessionID) async throws -> MeetingCaptureStopResult {
        MeetingCaptureStopResult(tracks: [], stoppedAt: Date())
    }

    func shutdownForTermination() async {}
}

private final class StubProcessingController: MeetingProcessingControlling {
    func process(
        session: MeetingSession,
        sessionDirectory: URL,
        progress: @escaping @MainActor (MeetingProcessingStage) -> Void
    ) async throws -> MeetingProcessingResult {
        throw CancellationError()
    }
}

@MainActor
private final class StubArbiter: MeetingAudioActivityArbitrating {
    func acquireMeetingCapture() async throws -> MeetingAudioActivityLease {
        MeetingAudioActivityLease(id: UUID())
    }

    func release(_ lease: MeetingAudioActivityLease) async {}
}
