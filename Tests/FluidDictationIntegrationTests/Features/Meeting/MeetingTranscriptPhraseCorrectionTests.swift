@testable import FluidVoice_Debug
import XCTest

/// A phrase corrected on the page goes through the coordinator and the store into everything that reads the meeting.
@MainActor
final class MeetingTranscriptPhraseCorrectionTests: XCTestCase {
    private typealias Edit = MeetingTranscriptTextEdit

    private struct Fixture {
        let directory: URL
        let store: MeetingSessionStore
        let coordinator: MeetingSessionCoordinator
        let session: MeetingSession
        let ada: SessionSpeakerID

        func stored() async throws -> MeetingSession {
            let session = try await self.store.load(id: self.session.id)
            return try XCTUnwrap(session)
        }
    }

    /// Ada, Grace, Ada, stored word by word as a finished transcription stores them.
    private func makeFixture(_ texts: [String] = ["Hello there.", "Let us start with queue books today.", "Agreed."],
                             redactor: (any TranscriptTextRedacting)? = nil,
                             prepare: (inout MeetingSession) -> Void = { _ in }) async throws -> Fixture {
        let directory = PichiMeetingUIFixtures.temporaryDirectory("phrase-correction")
        self.addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        var session = PichiMeetingUIFixtures.wordByWord(PichiMeetingUIFixtures.withFinalizedAudio(
            PichiMeetingUIFixtures.withTranscript(PichiMeetingUIFixtures.session("Review", state: .completed), texts: texts)))
        prepare(&session)
        let store = MeetingSessionStore(rootDirectory: directory)
        try await store.create(session)
        let coordinator = redactor == nil ? try PichiMeetingUICoordinators.make(store: store) : MeetingSessionCoordinator(
            store: store, capture: PichiMeetingUIStubCapture(), processing: PichiMeetingUIStubProcessing(),
            audioArbiter: PichiMeetingUIStubArbiter(), settings: try PichiMeetingEnglishSpeechSettings.make(), redactorProvider: { redactor })
        return Fixture(directory: directory, store: store, coordinator: coordinator, session: session, ada: session.speakers[0].id)
    }

    /// What the page sends for a phrase typed over the paragraph that shows it.
    private func edits(_ phrase: String, _ replacement: String, in session: MeetingSession) async throws -> (edits: [Edit], speaker: SessionSpeakerID?) {
        let rows = try await MeetingResultTranscriptProjection.make(for: session).rows(matching: .init(session), includeEchoes: false)
        let row = try XCTUnwrap(rows.first { $0.paragraph.text.contains(phrase) }, "\(phrase) in \(rows.map(\.paragraph.text))")
        let text = row.paragraph.text
        let edit = try XCTUnwrap(DictionaryInlineTextEdit(sourceText: text, range: (text as NSString).range(of: phrase)))
        return (try MeetingTranscriptTextCorrection.edits(in: row.paragraph, at: 0, for: edit, replacement: replacement), row.presentation.participantID)
    }

    private func correct(_ phrase: String, _ replacement: String, in fixture: Fixture) async throws -> MeetingSession {
        let correction = try await self.edits(phrase, replacement, in: fixture.stored())
        return try await fixture.coordinator.editTranscriptTexts(sessionID: fixture.session.id, edits: correction.edits, shownUnder: correction.speaker)
    }

    private func paragraphs(_ session: MeetingSession) async throws -> [MeetingResultTranscriptProjection.Row] {
        try await MeetingResultTranscriptProjection.make(for: session).rows(matching: .init(session), includeEchoes: false)
    }

    // MARK: - Readers

    func testACorrectedPhraseReachesEverythingThatReadsTheMeeting() async throws {
        let fixture = try await self.makeFixture()
        let before = try await self.paragraphs(fixture.session)
        _ = try await self.correct("queue books", "QuickBooks", in: fixture)
        let stored = try await MeetingSessionStore(rootDirectory: fixture.directory).load(id: fixture.session.id)
        let session = try XCTUnwrap(stored, "The correction is on disk")

        // Both words stay stored with their own identity, time and speaker. The rest is untouched.
        XCTAssertEqual(session.transcriptSegments.count, fixture.session.transcriptSegments.count)
        for (old, new) in zip(fixture.session.transcriptSegments, session.transcriptSegments) {
            guard ["queue", "books"].contains(old.text) else { XCTAssertEqual(new, old, old.text); continue }
            var expected = old
            expected.text = old.text == "queue" ? "QuickBooks" : " "
            expected.originalText = old.text
            expected.isUserTextEdited = true
            expected.revision = old.revision + 1
            XCTAssertEqual(new, expected, old.text)
        }

        let line = "Let us start with QuickBooks today."
        let after = try await self.paragraphs(session)
        XCTAssertEqual(after.map(\.paragraph.text), ["Hello there.", line, "Agreed."])
        XCTAssertEqual(after.map(\.memberIDs), before.map(\.memberIDs), "The paragraphs stay as they were")
        XCTAssertEqual(after.map(\.presentation.participantID), before.map(\.presentation.participantID))
        XCTAssertTrue(MeetingTranscriptExporter.text(for: session).contains(line), "Copy and text export")
        XCTAssertTrue(MeetingTranscriptExporter.markdown(for: session).contains("Let us start with QuickBooks today"), "Markdown export")
        let json = try XCTUnwrap(String(data: MeetingTranscriptExporter.json(for: session), encoding: .utf8))
        XCTAssertTrue(json.contains("QuickBooks"))
        XCTAssertEqual(MeetingListSearch.transcriptMatches("quickbooks", in: [session]), [session.id])
        XCTAssertEqual(MeetingListSearch.transcriptMatches("queue", in: [session]), [], "The old words are not found")
        let summary = PichiMeetingSummaryInput.turns(for: session).map(\.text)
        XCTAssertTrue(summary.contains("QuickBooks"))
        XCTAssertFalse(summary.contains { $0.trimmingCharacters(in: .whitespaces).isEmpty }, "An emptied word is no line of a summary")
        XCTAssertNotEqual(PichiMeetingSummaryInput.fingerprint(session), PichiMeetingSummaryInput.fingerprint(fixture.session), "A written summary is out of date")
        let played = try MeetingSegmentPlaybackPlan.segmentRange(in: session, segmentIDs: after[1].memberIDs)
        let original = try MeetingSegmentPlaybackPlan.segmentRange(in: fixture.session, segmentIDs: before[1].memberIDs)
        XCTAssertEqual(played.start, original.start)
        XCTAssertEqual(played.end, original.end)
    }

    // MARK: - Undo and refusals

    func testOneUndoRestoresTheWholePhrase() async throws {
        let fixture = try await self.makeFixture()
        let corrected = try await self.correct("start with queue books", "begin with QuickBooks", in: fixture)
        XCTAssertEqual(corrected.transcriptSegments.filter { $0.isUserTextEdited == true }.count, 3)
        XCTAssertTrue(fixture.coordinator.canUndoCorrection(sessionID: fixture.session.id))
        let undone = try await fixture.coordinator.undoTranscriptCorrection(sessionID: fixture.session.id)
        XCTAssertEqual(undone.transcriptSegments, fixture.session.transcriptSegments)
        let stored = try await fixture.stored()
        XCTAssertEqual(stored.transcriptSegments, fixture.session.transcriptSegments)
        XCTAssertFalse(fixture.coordinator.canUndoCorrection(sessionID: fixture.session.id), "One phrase is one step")
    }

    func testAWordChangedMeanwhileRefusesTheWholePhrase() async throws {
        let fixture = try await self.makeFixture()
        let phrase = try await self.edits("queue books", "QuickBooks", in: fixture.session)
        let books = try XCTUnwrap(fixture.session.transcriptSegments.first { $0.text == "books" })
        let changed = try await fixture.coordinator.editTranscriptText(sessionID: fixture.session.id, segmentID: books.id,
                                                                       text: "cooks", expectedRevision: books.revision)
        for (edits, error) in [(phrase.edits, MeetingDomainError.staleTranscriptEdit),
                               (phrase.edits + [.init(segmentID: UUID(), text: "word", expectedRevision: 0)], .segmentNotFound)] {
            do {
                _ = try await fixture.coordinator.editTranscriptTexts(sessionID: fixture.session.id, edits: edits)
                XCTFail("\(error)")
            } catch let refusal { XCTAssertEqual(refusal as? MeetingDomainError, error) }
            let stored = try await fixture.stored()
            XCTAssertEqual(stored.transcriptSegments, changed.transcriptSegments, "No word of a refused phrase is stored")
        }
    }

    func testTheSameWordsAreNeitherSavedNorUndone() async throws {
        let fixture = try await self.makeFixture()
        let word = fixture.session.transcriptSegments[0]
        let result = try await fixture.coordinator.editTranscriptTexts(
            sessionID: fixture.session.id, edits: [.init(segmentID: word.id, text: word.text, expectedRevision: word.revision)])
        XCTAssertEqual(result.transcriptSegments, fixture.session.transcriptSegments)
        XCTAssertFalse(fixture.coordinator.canUndoCorrection(sessionID: fixture.session.id))
    }

    func testAFailedSaveChangesNothingAndCanBeRepeated() async throws {
        let fixture = try await self.makeFixture()
        let folder = fixture.directory.appendingPathComponent(fixture.session.id.uuidString).path
        let correction = try await self.edits("queue books", "QuickBooks", in: fixture.session)
        func save() async throws -> MeetingSession {
            try await fixture.coordinator.editTranscriptTexts(sessionID: fixture.session.id, edits: correction.edits, shownUnder: correction.speaker)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder) }
        do { _ = try await save(); XCTFail("A folder that cannot be written refuses the correction") } catch {}
        XCTAssertFalse(fixture.coordinator.canUndoCorrection(sessionID: fixture.session.id))
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder)
        let refused = try await fixture.stored()
        XCTAssertEqual(refused.transcriptSegments, fixture.session.transcriptSegments)
        let saved = try await save()
        XCTAssertTrue(MeetingTranscriptExporter.text(for: saved).contains("Let us start with QuickBooks today."), "The same draft is stored on the next attempt")
    }

    // MARK: - Shown before it is stored

    /// The page shows a correction while it is being stored. When the stored meeting takes over, not a word or a name changes.
    func testThePageShowsWhatIsStoredThen() async throws {
        typealias Input = MeetingTranscriptExporter.ReadingInput
        let fixture = try await self.makeFixture { session in
            session.speakerLabelsEnabled = false
            for index in session.transcriptSegments.indices.suffix(1) {
                session.transcriptSegments[index].speakerID = nil
                session.transcriptSegments[index].attributionState = .unassigned
            }
        }
        let id = fixture.session.id, ada = fixture.ada, grace = fixture.session.speakers[1].id, katherine = SessionSpeakerID()
        let words = try await self.edits("queue books", "QuickBooks", in: fixture.session)
        let turn = fixture.session.transcriptSegments.filter { $0.speakerID == grace }.map(\.id)
        let unknown = fixture.session.transcriptSegments.filter { $0.speakerID == nil }.map(\.id)
        let names = MeetingSpeakerEdits(names: [ada: " Ada Lovelace "], merges: [katherine: grace])
        let coordinator = fixture.coordinator
        for (name, change, store) in [
            ("words", { _ = try $0.apply(words.edits, shownUnder: words.speaker) },
             { try await coordinator.editTranscriptTexts(sessionID: id, edits: words.edits, shownUnder: words.speaker) }),
            ("a new speaker", { _ = try $0.nameUnknownSegments(ids: unknown, displayName: "Katherine", speakerID: katherine) },
             { try await coordinator.nameUnknownSegments(sessionID: id, segmentIDs: unknown, displayName: "Katherine", speakerID: katherine) }),
            ("names and a merge", { try $0.apply(names) }, { try await coordinator.editSpeakers(sessionID: id, edits: names) }),
            ("a moved paragraph", { _ = try $0.reassignSegments(ids: turn, to: ada) { _ in true } },
             { try await coordinator.reassignSegments(sessionID: id, segmentIDs: turn, to: ada) }),
            ("this is me", { try $0.setLocalUserSpeaker(id: ada, speakerNameFormat: AppLocalization.text("Speaker %lld")) },
             { try await coordinator.setLocalUserSpeaker(sessionID: id, speakerID: ada) }),
        ] as [(String, (inout MeetingSession) throws -> Void, () async throws -> MeetingSession)] {
            func check(_ name: String, _ change: (inout MeetingSession) throws -> Void, _ store: () async throws -> MeetingSession) async throws {
                let before = try await fixture.stored()
                var shown = before
                try change(&shown)
                XCTAssertNotEqual(Input(shown), Input(before), name)
                let stored = try await store()
                XCTAssertEqual(Input(shown), Input(stored), "\(name): the page would group its text again")
                XCTAssertEqual(shown.speakers, stored.speakers, name)
                XCTAssertEqual(shown.transcriptSegments, stored.transcriptSegments, name)
            }
            try await check(name, change, store)
            try await check("undo of \(name)", { coordinator.correctionUndo(sessionID: id)(&$0) }, { try await coordinator.undoTranscriptCorrection(sessionID: id) })
            _ = try await store()
        }
    }

    /// Something else may be stored just then: a title, a summary, the clean-up of old audio. A correction that is on screen
    /// waits for it instead of being taken back.
    func testAShownCorrectionWaitsForWhateverElseIsStored() async throws {
        let fixture = try await self.makeFixture()
        let id = fixture.session.id
        let words = try await self.edits("queue books", "QuickBooks", in: fixture.session)
        let rename = Task { try await fixture.coordinator.renameSession(sessionID: id, to: "Renamed") }
        while fixture.coordinator.canMutateSession(id) { await Task.yield() }
        XCTAssertTrue(fixture.coordinator.canMutateSession(id, afterOtherEdits: true), "The page stays open for corrections")
        await fixture.coordinator.waitForOtherEdits()
        _ = try await fixture.coordinator.editTranscriptTexts(sessionID: id, edits: words.edits, shownUnder: words.speaker)
        _ = try await rename.value
        let stored = try await fixture.stored()
        XCTAssertEqual(stored.title, "Renamed")
        XCTAssertTrue(MeetingTranscriptExporter.text(for: stored).contains("QuickBooks"))
    }

    // MARK: - Speakers

    /// Words without a speaker of their own are read under their neighbors' one. Corrected, they must not fall out of the paragraph.
    func testACorrectedWordStaysWithTheSpeakerItWasShownUnder() async throws {
        let fixture = try await self.makeFixture(["Начало и продолжение."]) { session in
            session.transcriptIsComplete = true
            session.processingAttempts = [.init(id: UUID(), startedAt: session.startedAt, completedAt: session.endedAt, stage: .completed, pipelineVersion: 13)]
            for index in session.transcriptSegments.indices {
                session.transcriptSegments[index].nativePrecision = nil
                session.transcriptSegments[index].nativeUnitID = nil
                session.transcriptSegments[index].nativeTiming = nil
            }
            session.transcriptSegments[1].speakerID = nil
            session.transcriptSegments[1].attributionState = .unassigned
        }
        let before = try await self.paragraphs(fixture.session)
        XCTAssertEqual(before.map(\.paragraph.text), ["Начало и продолжение."], "The unassigned word is read inside its neighbors' turn")
        XCTAssertEqual(before.first?.presentation.participantID, fixture.ada)

        let corrected = try await self.correct("и", "или", in: fixture)
        XCTAssertEqual(corrected.transcriptSegments[1].speakerID, fixture.ada)
        XCTAssertEqual(corrected.transcriptSegments[1].attributionState, .assigned)
        let after = try await self.paragraphs(corrected)
        XCTAssertEqual(after.map(\.paragraph.text), ["Начало или продолжение."])
        XCTAssertEqual(after.first?.presentation.participantID, fixture.ada)
        let undone = try await fixture.coordinator.undoTranscriptCorrection(sessionID: fixture.session.id)
        XCTAssertEqual(undone.transcriptSegments, fixture.session.transcriptSegments, "Undo takes the speaker back as well")
    }

    /// A participant who is still called "Speaker 2" keeps the corrected word. With automatic speakers off a paragraph
    /// can belong to nobody, and correcting it does not change that.
    func testACorrectionNeverMovesAWordToAnotherSpeaker() async throws {
        for (name, phrase, replacement, change) in [
            ("provisional", "queue", "cue", { (session: inout MeetingSession) in
                session.speakers[1].identityIsProvisional = true
                for index in session.transcriptSegments.indices where session.transcriptSegments[index].speakerID == session.speakers[1].id {
                    session.transcriptSegments[index].speakerIdentityIsProvisional = true
                }
            }),
            ("unknown", "Agreed", "Approved", { session in
                let last = session.transcriptSegments.count - 1
                session.speakerLabelsEnabled = false
                session.transcriptSegments[last].speakerID = nil
                session.transcriptSegments[last].attributionState = .unassigned
                session.transcriptSegments[last].start = .init(value: 120_000, timescale: 1000)
                session.transcriptSegments[last].end = .init(value: 121_500, timescale: 1000)
                session.transcriptSegments[last].nativeTiming = .init(start: 120, end: 121.5)
            }),
        ] as [(String, String, String, (inout MeetingSession) -> Void)] {
            let fixture = try await self.makeFixture(prepare: change)
            let before = try await self.paragraphs(fixture.session)
            XCTAssertEqual(before.contains { $0.presentation.participantID == nil }, name == "unknown", name)
            let corrected = try await self.correct(phrase, replacement, in: fixture)
            let after = try await self.paragraphs(corrected)
            XCTAssertEqual(after.map(\.memberIDs), before.map(\.memberIDs), name)
            XCTAssertEqual(after.map(\.presentation.participantID), before.map(\.presentation.participantID), name)
            XCTAssertEqual(corrected.transcriptSegments.map(\.speakerID), fixture.session.transcriptSegments.map(\.speakerID), name)
        }
    }

    func testNamingAnUnknownParagraphNamesAllItsWordsInOneStep() async throws {
        let fixture = try await self.makeFixture { session in
            for index in session.transcriptSegments.indices where session.transcriptSegments[index].speakerID == session.speakers[1].id {
                session.transcriptSegments[index].speakerID = nil
                session.transcriptSegments[index].attributionState = .unassigned
            }
        }
        let unknown = fixture.session.transcriptSegments.filter { $0.speakerID == nil }.map(\.id)
        XCTAssertGreaterThan(unknown.count, 1)
        func name(_ ids: [MeetingTranscriptSegmentID], _ name: String) async throws -> MeetingSession {
            try await fixture.coordinator.nameUnknownSegments(sessionID: fixture.session.id, segmentIDs: ids, displayName: name)
        }
        let known = fixture.session.transcriptSegments[0].id
        for (ids, text, error) in [(unknown, "  ", MeetingDomainError.emptySpeakerName), ([known], "Grace", .segmentAlreadyAssigned),
                                   (unknown + [UUID()], "Grace", .segmentNotFound), ([], "Grace", .segmentNotFound)] {
            do { _ = try await name(ids, text); XCTFail("\(error)") } catch let refusal { XCTAssertEqual(refusal as? MeetingDomainError, error) }
        }
        let named = try await name(unknown, "Katherine")
        let katherine = try XCTUnwrap(named.speakers.first { $0.displayName == "Katherine" })
        XCTAssertEqual(named.speakers.count, fixture.session.speakers.count + 1, "One participant for the whole paragraph")
        XCTAssertEqual(named.transcriptSegments.filter { $0.speakerID == katherine.id }.map(\.id), unknown)
        XCTAssertEqual(named.transcriptSegments.map(\.text), fixture.session.transcriptSegments.map(\.text))
        let shown = try await self.paragraphs(named)
        XCTAssertEqual(shown.first { $0.memberIDs == unknown }?.presentation.participantID, katherine.id)

        let undone = try await fixture.coordinator.undoTranscriptCorrection(sessionID: fixture.session.id)
        XCTAssertEqual(undone.speakers, fixture.session.speakers)
        XCTAssertEqual(undone.transcriptSegments, fixture.session.transcriptSegments)
        XCTAssertFalse(fixture.coordinator.canUndoCorrection(sessionID: fixture.session.id))
    }

    // MARK: - Personal data

    private struct NameRedactor: TranscriptTextRedacting {
        nonisolated var checkpointIdentity: String? { "synthetic-names" }
        func prepareForMeeting() async throws {}
        func redactWithSpans(_ text: String) async throws -> TranscriptTextRedaction {
            let source = text as NSString, range = source.range(of: "Ivan Testov")
            guard range.location != NSNotFound else { return .init(text: text, spans: []) }
            return .init(text: source.replacingCharacters(in: range, with: "[PERSON]"), spans: [.init(range: range, replacement: "[PERSON]")])
        }
    }

    /// In a meeting that hides personal data a corrected phrase passes the same filter before it is stored.
    func testAPhraseWithPersonalDataIsHiddenBeforeItIsStored() async throws {
        let fixture = try await self.makeFixture(redactor: NameRedactor()) { $0.piiRedactionEnabled = true }
        let corrected = try await self.correct("queue books", "Ivan Testov", in: fixture)
        XCTAssertFalse(MeetingTranscriptExporter.text(for: corrected).contains("Testov"), MeetingTranscriptExporter.text(for: corrected))
        XCTAssertTrue(corrected.transcriptSegments.allSatisfy { $0.originalText == nil }, "The words before the correction are not kept either")
        let manifest = fixture.directory.appendingPathComponent(fixture.session.id.uuidString).appendingPathComponent("session.json")
        let written = try XCTUnwrap(String(data: Data(contentsOf: manifest), encoding: .utf8))
        XCTAssertFalse(written.contains("Ivan") || written.contains("Testov"))
    }
}
