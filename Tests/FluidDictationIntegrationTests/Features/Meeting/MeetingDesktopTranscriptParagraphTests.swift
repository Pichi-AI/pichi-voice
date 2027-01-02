import AppKit
import Foundation
import SwiftUI
@testable import FluidVoice_Debug
import XCTest

final class MeetingDesktopTranscriptParagraphTests: XCTestCase {
    private func session() -> MeetingSession {
        let configuration = MeetingCaptureConfiguration(mode: .inRoom, title: "Synthetic reading fixture",
            languageCode: "ru", microphone: .init(captureDeviceID: "fixture", displayName: "Fixture"))
        var session = MeetingSession(configuration: configuration, startedAt: Date(timeIntervalSince1970: 0),
            timebase: .init(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1,
                            firstPresentationTime: nil))
        session.state = .completed
        session.endedAt = Date(timeIntervalSince1970: 60)
        session.speakers = (0..<2).map { _ in
            .init(id: UUID(), displayName: "Same name", diarizationClusterID: nil,
                  trackKind: .microphone, isLocalUser: false, identityCandidates: [])
        }
        let track = UUID()
        session.transcriptSegments = ["Привет", ",", "обсудим", "план.", "Да.", "Продолжим."].enumerated().map { index, text in
            .init(id: UUID(), start: .init(value: Int64(index * 500), timescale: 1000),
                  end: .init(value: Int64(index * 500 + 400), timescale: 1000), sourceTrackID: track,
                  speakerID: session.speakers[index == 4 ? 1 : 0].id, text: text, revision: 0,
                  status: .final, overlap: .none, completeness: .complete, attributionState: .assigned,
                  nativePrecision: .word, nativeUnitID: "synthetic-word-\(index)",
                  nativeTiming: .init(start: Double(index) / 2, end: Double(index) / 2 + 0.4))
        }
        return session
    }

    /// One speaker who talks for several pages.
    private func longTurn() -> MeetingSession {
        var source = self.session()
        let prototype = source.transcriptSegments[0]
        source.transcriptSegments = (0..<1800).map { index in
            var word = prototype
            word.id = UUID()
            word.text = "слово\(index)"
            word.start = .init(value: Int64(index), timescale: 10)
            word.end = .init(value: Int64(index + 1), timescale: 10)
            word.nativeUnitID = "fixture-\(index)"
            word.nativeTiming = .init(start: Double(index) / 10, end: Double(index + 1) / 10)
            return word
        }
        return source
    }

    private func projection(_ session: MeetingSession) async throws -> MeetingResultTranscriptProjection {
        try await MeetingResultTranscriptProjection.make(for: session)
    }

    func testProcessingProgressReusesOnlyTheSameReadingDocument() async throws {
        typealias Input = MeetingTranscriptExporter.ReadingInput
        var source = self.session()
        source.state = .processing
        source.processingAttempts = [.init(id: UUID(), startedAt: source.startedAt, stage: .pending, pipelineVersion: 14)]
        source.audioTracks = [.init(id: source.transcriptSegments[0].sourceTrackID,
            kind: .microphone,
            sourceIdentifier: "fixture",
            sourceDisplayName: "Fixture",
            format: nil,
            timebase: source.timebase,
            health: .waiting,
            chunks: [])]
        let projection = try await self.projection(source)
        let shown = try XCTUnwrap(projection.document(matching: Input(source), includeEchoes: false))
        source.processingAttempts[0].stage = .transcribing
        source.audioTracks[0].health.level = 0.6
        XCTAssertEqual(projection.document(matching: Input(source), includeEchoes: false), shown)
        var changed = source
        changed.speakerLabelsEnabled = false
        XCTAssertNil(projection.document(matching: Input(changed), includeEchoes: false))
        changed = source
        changed.audioTracks[0].kind = .applicationAudio
        XCTAssertNil(projection.document(matching: Input(changed), includeEchoes: false))
        changed = source
        changed.processingAttempts[0].id = UUID()
        XCTAssertNil(projection.document(matching: Input(changed), includeEchoes: false))
        changed = source
        changed.transcriptSegments[0].text += "!"
        XCTAssertNil(projection.document(matching: Input(changed), includeEchoes: false))
        changed = source
        changed.state = .completed
        XCTAssertNil(projection.document(matching: Input(changed), includeEchoes: false))
    }

    func testOnlyDirectAssignmentsCanSkipSpeakerResolution() {
        var source = self.session()
        func direct() -> Bool {
            MeetingTranscriptExporter.hasDirectReadingOwners(source.transcriptSegments, speakers: source.speakers)
        }
        XCTAssertTrue(direct())
        source.speakers[0].generatedParticipantNumber = 1
        XCTAssertFalse(direct())
        source = self.session()
        source.speakers.append(source.speakers[0])
        XCTAssertFalse(direct())
        source = self.session()
        source.speakers[0].identityIsProvisional = true
        XCTAssertFalse(direct())
        source = self.session()
        source.speakers[0].mergedIntoSpeakerID = source.speakers[1].id
        XCTAssertFalse(direct())
        source = self.session()
        source.speakers[0].displayName = " "
        XCTAssertFalse(direct())
        source = self.session()
        source.transcriptSegments[0].speakerID = UUID()
        XCTAssertFalse(direct())
        source.transcriptSegments[0].speakerID = nil
        XCTAssertFalse(direct())
        source = self.session()
        source.transcriptSegments[0].attributionState = .unassigned
        XCTAssertFalse(direct())
    }

    func testDirectAndUnresolvedWordsUseTheSameReadingAcrossLiveAndSavedViews() async throws {
        var source = self.session()
        for unresolved in [false, true] {
            if unresolved {
                source.transcriptSegments[2].speakerID = nil
                source.transcriptSegments[2].attributionState = .unassigned
            }
            let projection = try await self.projection(source)
            let rows = projection.rows(matching: .init(source), includeEchoes: false)
            let live = try await MeetingSessionCoordinator.protectedLiveHistory(session: source, revision: 1, preview: nil)
            XCTAssertEqual(rows.flatMap { $0.paragraph.segments }, source.transcriptSegments)
            XCTAssertEqual(live.utterances.map(\.id), source.transcriptSegments.map(\.id))
            XCTAssertEqual(live.utterances.map(\.text), source.transcriptSegments.map(\.text))
            XCTAssertEqual(live.utterances.map { $0.participant?.participantID },
                           rows.flatMap { row in row.memberIDs.map { _ in row.presentation.participantID } })
        }
    }

    func testDesktopRowsGroupWordsAndKeepGenuineOneWordReply() async throws {
        let source = self.session()
        let projection = try await self.projection(source)
        let rows = projection.rows(matching: .init(source), includeEchoes: false)
        XCTAssertEqual(rows.count, 3)
        XCTAssertEqual(rows.map { $0.paragraph.text }, ["Привет, обсудим план.", "Да.", "Продолжим."])
        XCTAssertEqual(rows.map(\.memberIDs), [Array(source.transcriptSegments.prefix(4).map(\.id)),
            [source.transcriptSegments[4].id], [source.transcriptSegments[5].id]])
        XCTAssertEqual(rows.flatMap { $0.paragraph.segments }, source.transcriptSegments)
        XCTAssertEqual(rows[0].presentation.participantID, source.speakers[0].id)
        XCTAssertEqual(rows[1].presentation.participantID, source.speakers[1].id,
                       "Equal display names cannot collapse different participants")
        let interval = try MeetingSegmentPlaybackPlan.segmentRange(in: source, segmentIDs: rows[0].memberIDs)
        XCTAssertEqual(interval.start, source.transcriptSegments[0].start)
        XCTAssertEqual(interval.end, source.transcriptSegments[3].end)
    }

    func testTranscriptPageChangesRespectBoundsAndKeepAnActiveEditMounted() {
        typealias Navigation = MeetingResultTranscriptProjection.Document.Navigation
        let editing = Navigation(requested: 1, pageCount: 3, isEditing: true)
        XCTAssertEqual(editing.index, 1)
        XCTAssertNil(editing.previous)
        XCTAssertNil(editing.next)
        let ready = Navigation(requested: 1, pageCount: 3, isEditing: false)
        XCTAssertEqual(ready.previous, 0)
        XCTAssertEqual(ready.next, 2)
        let shorter = Navigation(requested: 2, pageCount: 1, isEditing: false)
        XCTAssertEqual(shorter.index, 0)
        XCTAssertNil(shorter.previous)
        XCTAssertNil(shorter.next)
    }

    func testPagerLocksOnlyWhileTheDraftIsOnTheShownPage() async throws {
        typealias Document = MeetingResultTranscriptProjection.Document
        let source = self.session()
        let projection = try await self.projection(source)
        let original = try XCTUnwrap(projection.rows(matching: .init(source), includeEchoes: false).first)
        let rows = (0...Document.maximumRowsPerPage).map { index in
            var member = original.paragraph.firstSegment
            member.id = UUID()
            member.text = "Реплика \(index)"
            return MeetingResultTranscriptProjection.Row(paragraph: .init(segments: [member]),
                                                         presentation: original.presentation)
        }
        let document = Document(rows)
        XCTAssertEqual(document.pages.count, 2)
        let lastTurn = try XCTUnwrap(rows.last?.paragraph.firstSegment.id)

        // The draft's turn moved to page 2 after a refresh: page 1 shows no editor and stays navigable.
        let elsewhere = Document.Navigation(requested: 0, document: document, editing: lastTurn)
        XCTAssertFalse(elsewhere.isEditing)
        XCTAssertEqual(elsewhere.next, 1)
        // On the page that renders the draft, paging would destroy it.
        let mounted = Document.Navigation(requested: 1, document: document, editing: lastTurn)
        XCTAssertTrue(mounted.isEditing)
        XCTAssertNil(mounted.previous)
        // A draft whose turn no longer exists cannot lock the reader.
        let removed = Document.Navigation(requested: 1, document: document, editing: UUID())
        XCTAssertFalse(removed.isEditing)
        XCTAssertEqual(removed.previous, 0)
        // An out-of-range request is clamped before the page is checked.
        XCTAssertTrue(Document.Navigation(requested: 9, document: document, editing: lastTurn).isEditing)
        XCTAssertFalse(document.page(5, renders: lastTurn))
    }

    func testPagesBoundControlsAndSelectableTextWithoutLosingGraphemes() async throws {
        typealias Document = MeetingResultTranscriptProjection.Document
        let source = self.session()
        let projection = try await self.projection(source)
        let original = try XCTUnwrap(projection.rows(matching: .init(source), includeEchoes: false).first)
        let texts = Array(repeating: "Короткая реплика", count: Document.maximumRowsPerPage + 1)
            + [String(repeating: "👩🏽‍💻", count: Document.maximumCharactersPerPage + 2),
               String(repeating: "слово  ", count: Document.maximumCharactersPerPage / 3)]
        let rows = texts.map { text in
            var member = original.paragraph.firstSegment
            member.id = UUID()
            member.text = text
            return MeetingResultTranscriptProjection.Row(paragraph: .init(segments: [member]),
                                                         presentation: original.presentation)
        }
        let document = Document(rows)
        XCTAssertEqual(document.pages.first?.count, Document.maximumRowsPerPage)
        for page in document.pages {
            XCTAssertFalse(page.isEmpty)
            XCTAssertLessThanOrEqual(page.count, Document.maximumRowsPerPage)
            XCTAssertLessThanOrEqual(page.reduce(0) { $0 + $1.text.count }, Document.maximumCharactersPerPage)
            XCTAssertEqual(Set(page.map(\.id)).count, page.count)
        }
        let entries = document.pages.flatMap { $0 }
        XCTAssertEqual(entries.map(\.rowIndex), entries.map(\.rowIndex).sorted())
        for (index, row) in rows.enumerated() {
            let pieces = entries.filter { $0.rowIndex == index }
            XCTAssertTrue(pieces.allSatisfy { $0.id == row.id })
            XCTAssertEqual(pieces.map(\.text).joined(), row.paragraph.text)
        }
    }

    @MainActor
    func testFallbackSharesOneTextBudgetAcrossPhraseSizedSegments() throws {
        var source = self.session()
        let limit = MeetingResultTranscriptProjection.Document.maximumCharactersPerPage
        for index in source.transcriptSegments.indices {
            source.transcriptSegments[index].text = String(repeating: "ё", count: limit - 1)
        }
        let preview = try XCTUnwrap(MeetingStoredTranscriptRows(session: source))
        XCTAssertTrue(preview.hasMore)
        XCTAssertEqual(preview.segments.map { $0.text.count }, [limit - 1, 1])
        XCTAssertEqual(preview.segments.map(\.id), source.transcriptSegments.prefix(2).map(\.id))
        XCTAssertEqual(source.transcriptSegments[1].text.count, limit - 1)
    }

    @MainActor
    func testLongHistoryPageContinuesOriginalCorrectionAndPlaybackTurn() async throws {
        var source = self.longTurn()
        let members = source.transcriptSegments
        source.transcriptSegments.reverse()
        guard case let .result(saved) = MeetingTranscriptionCanvasState.history(source) else {
            return XCTFail("The completed long fixture should open its history result")
        }
        let loading = try XCTUnwrap(MeetingStoredTranscriptRows(session: saved))
        XCTAssertTrue(loading.hasMore)
        XCTAssertEqual(loading.segments.map(\.id),
                       members.prefix(MeetingResultTranscriptProjection.Document.maximumRowsPerPage).map(\.id))

        let projection = try await self.projection(saved)
        let document = try XCTUnwrap(projection.document(matching: .init(saved), includeEchoes: false))
        XCTAssertEqual(document.rows.count, 1)
        XCTAssertGreaterThan(document.pages.count, 1)
        let lastPage = try XCTUnwrap(document.pages.last?.last)
        let firstPage = try XCTUnwrap(document.pages.first?.first)
        XCTAssertEqual(firstPage.id, lastPage.id)
        XCTAssertNotEqual(firstPage.textIdentity(in: saved, page: 0),
                          lastPage.textIdentity(in: saved, page: document.pages.count - 1))
        XCTAssertNotEqual(firstPage.textIdentity(in: saved, page: 0),
                          firstPage.textIdentity(in: self.session(), page: 0))
        let turn = document.rows[lastPage.rowIndex]
        XCTAssertEqual(document.pages.flatMap { $0 }.map(\.text).joined(), turn.paragraph.text)
        XCTAssertEqual(turn.memberIDs, members.map(\.id))
        // A word corrected on the last page is a word of the whole turn, not of the page's beginning.
        let last = try XCTUnwrap(members.last)
        let edit = try XCTUnwrap(DictionaryInlineTextEdit(sourceText: lastPage.text, range: (lastPage.text as NSString).range(of: last.text)))
        let start = document.start(of: lastPage, onPage: document.pages.count - 1)
        XCTAssertEqual(start + lastPage.text.utf16.count, turn.paragraph.text.utf16.count)
        XCTAssertEqual(try MeetingTranscriptTextCorrection.edits(in: turn.paragraph, at: start, for: edit, replacement: "конец"),
                       [.init(segmentID: last.id, text: "конец", expectedRevision: last.revision)])
        XCTAssertThrowsError(try MeetingTranscriptTextCorrection.edits(in: turn.paragraph, at: 0, for: edit, replacement: "конец")) {
            XCTAssertEqual($0 as? MeetingDomainError, .staleTranscriptEdit)
        }
        let audio = try MeetingSegmentPlaybackPlan.segmentRange(in: saved, segmentIDs: turn.memberIDs)
        XCTAssertEqual(audio.start, members.first?.start)
        XCTAssertEqual(audio.end, last.end)
        XCTAssertTrue(MeetingTranscriptExporter.text(for: saved).contains(turn.paragraph.text))
    }

    func testRetiredSessionOrEditedSourceCannotRenderCachedRows() async throws {
        let source = self.session(), projection = try await self.projection(source)
        var changed = source
        changed.id = UUID()
        XCTAssertTrue(projection.rows(matching: .init(changed), includeEchoes: false).isEmpty)
        changed = source
        changed.transcriptSegments[0].revision += 1
        changed.transcriptSegments[0].text = "Changed"
        XCTAssertTrue(projection.rows(matching: .init(changed), includeEchoes: true).isEmpty)
        changed = source
        changed.profileOwnership = .init(profileID: "synthetic-account", issuer: "https://identity.invalid",
            subject: "source", internalUserID: "source", organizationID: "organization", workspaceID: "workspace")
        XCTAssertTrue(projection.rows(matching: .init(changed), includeEchoes: false).isEmpty,
                      "An owner-only same-UUID replacement invalidates the cached source")
        changed = source
        changed.title = "Title changes do not change transcript membership"
        XCTAssertEqual(projection.rows(matching: .init(changed), includeEchoes: false).count, 3)
    }

    func testEchoEvidenceViewKeepsOriginalOrderAndSingleMemberPlayback() async throws {
        var source = self.session()
        var echo = source.transcriptSegments[0]
        echo.id = UUID(); echo.text = "Echo"; echo.isLikelyEcho = true
        echo.start = .init(value: 450, timescale: 1000)
        echo.end = .init(value: 490, timescale: 1000)
        source.transcriptSegments.insert(echo, at: 1)
        let projection = try await self.projection(source)
        let reading = projection.rows(matching: .init(source), includeEchoes: false)
        XCTAssertEqual(reading.count, 3)
        XCTAssertFalse(reading.flatMap(\.memberIDs).contains(echo.id))
        let evidence = projection.rows(matching: .init(source), includeEchoes: true)
        XCTAssertEqual(evidence.map(\.id), source.transcriptSegments.map(\.id))
        for row in evidence {
            XCTAssertEqual(row.memberIDs, [row.id])
            XCTAssertEqual(try MeetingSegmentPlaybackPlan.segmentRange(in: source, segmentIDs: row.memberIDs),
                           row.paragraph.firstSegment)
        }
        XCTAssertEqual(projection.rows(matching: .init(source), includeEchoes: false), reading)
    }

    func testACorrectionNamesTheStoredWordsItChangesAndTheirRevisions() async throws {
        var source = self.session()
        source.transcriptSegments[2].revision = 3
        let rows = try await self.projection(source).rows(matching: .init(source), includeEchoes: false)
        let paragraph = try XCTUnwrap(rows.first?.paragraph)
        let edit = try XCTUnwrap(DictionaryInlineTextEdit(sourceText: paragraph.text, range: (paragraph.text as NSString).range(of: "обсудим")))
        XCTAssertEqual(try MeetingTranscriptTextCorrection.edits(in: paragraph, at: 0, for: edit, replacement: "согласуем"),
                       [.init(segmentID: source.transcriptSegments[2].id, text: "согласуем", expectedRevision: 3)])
        XCTAssertThrowsError(try MeetingTranscriptTextCorrection.edits(in: rows[2].paragraph, at: 0, for: edit, replacement: "согласуем"),
                             "A correction typed over one paragraph cannot reach another")
        XCTAssertEqual(paragraph.segments, Array(source.transcriptSegments.prefix(4)), "Only the coordinator changes the meeting")
    }

    /// Regrouping an hour of words takes a moment. Until then the corrected words stand on the page they were read on.
    func testTheOpenPageStaysUntilACorrectionIsRegrouped() async throws {
        typealias Input = MeetingTranscriptExporter.ReadingInput
        let source = self.session(), projection = try await self.projection(source)
        var corrected = source
        corrected.transcriptSegments[0].text = "Здравствуйте"
        corrected.transcriptSegments[0].revision += 1
        XCTAssertNil(projection.document(matching: Input(corrected), includeEchoes: false))
        let regrouped = try await self.projection(corrected)
        for includeEchoes in [false, true] {
            let shown = try XCTUnwrap(projection.latest(for: corrected, Input(corrected), includeEchoes: includeEchoes))
            let before = try XCTUnwrap(projection.document(matching: Input(source), includeEchoes: includeEchoes))
            let after = try XCTUnwrap(regrouped.document(matching: Input(corrected), includeEchoes: includeEchoes))
            XCTAssertNotEqual(shown.document.pages, before.pages)
            XCTAssertEqual(shown.document.pages, after.pages)
            XCTAssertEqual(shown.document.rows.map(\.paragraph.segments), after.rows.map(\.paragraph.segments), "The next correction names these revisions")
            XCTAssertEqual(shown.document.rows.map(\.memberIDs), before.rows.map(\.memberIDs))
            XCTAssertEqual(shown.document.rows.map(\.presentation.participantID), before.rows.map(\.presentation.participantID))
            XCTAssertEqual(projection.latest(for: source, Input(source), includeEchoes: includeEchoes)?.document, before)
        }

        // Whatever is not a correction of this meeting never shows its words, not even for a moment.
        var others = Array(repeating: source, count: 5)
        others[0].id = UUID()
        others[1].profileOwnership = .init(profileID: "synthetic-account", issuer: "https://identity.invalid",
            subject: "source", internalUserID: "source", organizationID: "organization", workspaceID: "workspace")
        others[2].state = .processing
        for index in others[3].transcriptSegments.indices { others[3].transcriptSegments[index].id = UUID() }
        others[4].transcriptSegments = []
        for (index, other) in others.enumerated() {
            XCTAssertFalse(projection.isVersion(of: Input(other)), "\(index)")
            XCTAssertNil(projection.latest(for: other, Input(other), includeEchoes: false), "\(index)")
        }
    }

    /// One speaker can talk for many pages. Whatever is corrected on several of them before it is grouped again, every
    /// page still begins and ends with its own words.
    func testCorrectionsOfALongTurnMoveNoWordToAnotherPage() async throws {
        typealias Input = MeetingTranscriptExporter.ReadingInput
        let source = self.longTurn(), projection = try await self.projection(source)
        let before = try XCTUnwrap(projection.document(matching: Input(source), includeEchoes: false))
        var expected = before.pages.map { $0.map(\.text).joined() }
        XCTAssertGreaterThan(expected.count, 2)
        var corrected = source
        func correct(_ word: String, onPage page: Int, to text: String) throws {
            let index = try XCTUnwrap(corrected.transcriptSegments.firstIndex { $0.text == word })
            corrected.transcriptSegments[index].text = text
            corrected.transcriptSegments[index].revision += 1
            let place = (expected[page] as NSString).range(of: word)
            expected[page] = (expected[page] as NSString).replacingCharacters(in: place, with: text)
        }
        let second = expected[1].split(separator: " ").map(String.init)
        try correct(second[0], onPage: 1, to: "первое слово")
        try correct(second[10], onPage: 1, to: "я")
        try correct(try XCTUnwrap(second.last), onPage: 1, to: "последнее")
        try correct(try XCTUnwrap(expected[2].split(separator: " ").map(String.init).first), onPage: 2, to: "дальше")
        let shown = try XCTUnwrap(projection.latest(for: corrected, Input(corrected), includeEchoes: false)).document
        XCTAssertEqual(shown.pages.map { $0.map(\.text).joined() }, expected)
        XCTAssertEqual(expected.joined(), shown.rows[0].paragraph.text)
        XCTAssertEqual(shown.rows[0].paragraph.segments, corrected.transcriptSegments)
    }

    /// Names do not wait for the regrouping either: whatever was changed about the participants, each word is at once
    /// read under the name it will have afterwards.
    func testAnOpenPageShowsTheNamesTheMeetingHasNow() async throws {
        typealias Input = MeetingTranscriptExporter.ReadingInput
        var source = self.session()
        source.speakers[1].displayName = "Second"
        // The last paragraph belongs to nobody.
        source.speakerLabelsEnabled = false
        source.transcriptSegments[5].speakerID = nil
        source.transcriptSegments[5].attributionState = .unassigned
        source.audioTracks = [MeetingAudioTrack(id: source.transcriptSegments[5].sourceTrackID, kind: .microphone, sourceIdentifier: "fixture",
                                                sourceDisplayName: "Fixture", format: nil, timebase: source.timebase, health: .waiting, chunks: [])]
        let first = source.speakers[0].id, second = source.speakers[1].id
        let paragraph = Array(source.transcriptSegments.prefix(4).map(\.id)), reply = [source.transcriptSegments[4].id]
        let projection = try await self.projection(source)
        func labels(_ rows: [MeetingResultTranscriptProjection.Row]) -> [MeetingTranscriptSegmentID: String] {
            Dictionary(rows.flatMap { row in
                let label = row.paragraph.showsSpeakerLabel ? MeetingTranscriptExporter.captionLabel(for: row.presentation) : nil
                return row.memberIDs.map { ($0, label ?? "") }
            }, uniquingKeysWith: { first, _ in first })
        }
        let before = labels(projection.rows(matching: Input(source), includeEchoes: false))
        XCTAssertEqual(Set(before.values), ["Same name", "Second", ""])

        for (name, change) in [
            ("renamed", { try $0.apply(MeetingSpeakerEdits(names: [second: "Grace"])) }),
            ("merged", { try $0.apply(MeetingSpeakerEdits(names: [:], merges: [second: first])) }),
            ("you", { try $0.setLocalUserSpeaker(id: second, speakerNameFormat: "Speaker %lld") }),
            ("moved", { _ = try $0.reassignSegments(ids: paragraph, to: second) { _ in true } }),
            ("moved and renamed", {
                _ = try $0.reassignSegments(ids: reply, to: first) { _ in true }
                try $0.renameSpeaker(id: first, to: "Ada")
            }),
            ("named", { _ = try $0.nameUnknownSegments(ids: [$0.transcriptSegments[5].id], displayName: "Third", speakerID: UUID()) }),
        ] as [(String, (inout MeetingSession) throws -> Void)] {
            var changed = source
            try change(&changed)
            let shown = try XCTUnwrap(projection.latest(for: changed, Input(changed), includeEchoes: false), name)
            let regrouped = try await self.projection(changed)
            let after = labels(regrouped.rows(matching: Input(changed), includeEchoes: false))
            XCTAssertNotEqual(after, before, name)
            XCTAssertEqual(labels(shown.document.rows), after, name)
            XCTAssertEqual(shown.speakers, regrouped.readableSpeakers, name)
            XCTAssertEqual(shown.document.participantIDs, regrouped.document(matching: Input(changed), includeEchoes: false)?.participantIDs, name)
        }
    }

    func testCoverageDetailsMergeOverlappingReasonsWithoutChangingEvidence() throws {
        var source = self.session()
        let microphone = try XCTUnwrap(source.transcriptSegments.first?.sourceTrackID), application = UUID()
        source.audioTracks = [MeetingAudioTrack(id: microphone, kind: .microphone, sourceIdentifier: "fixture",
            sourceDisplayName: "Fixture", format: nil, timebase: source.timebase, health: .waiting, chunks: [])]
        source.transcriptIsComplete = false
        source.transcriptCoverageGaps = [
            .init(trackID: microphone, start: 0, end: 0.5, reason: .inadmissibleCaptureEra),
            .init(trackID: microphone, start: 0.25, end: 1, reason: .processingSkipped),
            .init(trackID: microphone, start: 1, end: 2, reason: .processingFailed),
            .init(trackID: microphone, start: 5, end: 6, reason: .providerTruncated),
            .init(trackID: application, start: 0, end: 0.5, reason: .missingOrUnreadableAudio),
            .init(trackID: microphone, start: .nan, end: 8, reason: .processingFailed),
            .init(trackID: microphone, start: 7, end: 7, reason: .processingFailed)
        ]
        let originalSegments = source.transcriptSegments
        let values = MeetingTranscriptExporter.coverageDetails(in: source)
        XCTAssertEqual(values.count, 2)
        let mic = try XCTUnwrap(values.first(where: { $0.trackID == microphone }))
        XCTAssertEqual(mic.kind, .microphone)
        XCTAssertEqual(mic.omittedSeconds, 3, accuracy: 0.000001)
        XCTAssertEqual(mic.intervalCount, 2)
        XCTAssertEqual(values.first(where: { $0.trackID == application })?.omittedSeconds, 0.5)
        XCTAssertEqual(source.transcriptSegments, originalSegments)
        XCTAssertEqual(source.transcriptCoverageGaps?.count, 7)
        XCTAssertEqual(source.transcriptIsComplete, false, "Presenting a count cannot erase a real warning")
        let english = try XCTUnwrap(MeetingTranscriptExporter.coverageDescription(in: source))
        XCTAssertTrue(english.contains("Microphone: 3.0 s. Audio intervals: 2."))
        let russian = try XCTUnwrap(MeetingTranscriptExporter.coverageDescription(in: source, language: .russian))
        XCTAssertTrue(russian.contains("Микрофон: 3,0 с. Участков: 2."))
    }

    func testAbsentOrInvalidCoverageDoesNotInventOmittedTime() {
        var source = self.session()
        XCTAssertTrue(MeetingTranscriptExporter.coverageDetails(in: source).isEmpty)
        XCTAssertNil(MeetingTranscriptExporter.coverageDescription(in: source))
        source.transcriptCoverageGaps = [.init(trackID: UUID(), start: -1, end: 1, reason: .processingFailed),
            .init(trackID: UUID(), start: 0, end: .infinity, reason: .processingFailed)]
        XCTAssertNil(MeetingTranscriptExporter.coverageDescription(in: source))
    }

    func testMarkdownUsesTheSameReadingParagraphsAsDesktopAndPlainText() async throws {
        let source = self.session()
        let rows = try await self.projection(source).rows(matching: .init(source), includeEchoes: false)
        let markdown = MeetingTranscriptExporter.markdown(for: source)
        XCTAssertEqual(markdown.components(separatedBy: "\n").filter { $0.hasPrefix("### ") }.count, rows.count)
        XCTAssertTrue(markdown.contains("Привет, обсудим план\\."))
        XCTAssertEqual(MeetingTranscriptExporter.text(for: source).components(separatedBy: "\n\n").count, rows.count)
        XCTAssertEqual(rows.flatMap { $0.paragraph.segments }, source.transcriptSegments)
    }

    func testMarkdownHeadingsFollowTheReadersLanguageAndTheAPIStaysEnglish() {
        var source = self.session()
        source.notes = "# Agenda\n- one"
        let russian = MeetingTranscriptExporter.markdown(for: source, language: .russian)
        XCTAssertTrue(russian.contains("## Заметки\n\n# Agenda\n- one\n\n## Расшифровка\n"), russian)
        XCTAssertFalse(russian.contains("## Notes"))
        XCTAssertFalse(russian.contains("## Transcript"))
        // The Local API and the command-line tool pass no language.
        XCTAssertTrue(MeetingTranscriptExporter.markdown(for: source).contains("## Notes\n\n# Agenda\n- one\n\n## Transcript\n"))
    }

    @MainActor
    func testAPlaybackFailureHasARussianText() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("playback-failure-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let playback = MeetingSegmentPlayback(store: MeetingSessionStore(rootDirectory: root))
        playback.toggle(sessionID: UUID(), segmentID: UUID())
        for _ in 0..<150 where playback.errorMessage == nil { try await Task.sleep(for: .milliseconds(20)) }
        for message in try [XCTUnwrap(playback.errorMessage), "This audio chunk could not be played."] {
            XCTAssertNotEqual(AppLocalization.text(message, language: .russian, bundle: .main), message)
        }
    }

    func testEqualStartTimesUseTheSameStableOrderInEveryReadingSurface() async throws {
        var source = self.session()
        source.transcriptSegments = Array(source.transcriptSegments.prefix(2))
        source.transcriptSegments[0].text = "Longer"
        source.transcriptSegments[0].start = .init(value: 0, timescale: 1)
        source.transcriptSegments[0].end = .init(value: 2, timescale: 1)
        source.transcriptSegments[1].text = "Shorter"
        source.transcriptSegments[1].speakerID = source.speakers[1].id
        source.transcriptSegments[1].start = .init(value: 0, timescale: 1)
        source.transcriptSegments[1].end = .init(value: 1, timescale: 1)
        let rows = try await self.projection(source).rows(matching: .init(source), includeEchoes: false)
        XCTAssertEqual(rows.map { $0.paragraph.text }, ["Shorter", "Longer"])
        for text in [MeetingTranscriptExporter.text(for: source), MeetingTranscriptExporter.markdown(for: source)] {
            XCTAssertLessThan(try XCTUnwrap(text.range(of: "Shorter")?.lowerBound),
                              try XCTUnwrap(text.range(of: "Longer")?.lowerBound))
        }
    }

    func testCancelledProjectionDoesNotPublishOrLeaveUnjoinedWork() async {
        let source = self.session()
        let task = Task { try await MeetingResultTranscriptProjection.make(for: source) }
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancelled source must not publish a projection") }
        catch { XCTAssertTrue(error is CancellationError) }
    }

    /// Explicit local fixture only. No source session, recording, model or preference is changed.
    @MainActor
    func testNativeReadingPreviewForExplicitLongTranscript() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let fixture = environment["PICHI_TRANSCRIPT_READING_FIXTURE"],
              let output = environment["PICHI_TRANSCRIPT_READING_OUTPUT"] else {
            throw XCTSkip("Opt-in native transcript preview requires an explicit local fixture and output directory")
        }
        let settings = SettingsStore.shared
        let previousTheme = settings.themePreference
        let previousThemeValue = settings.defaults.object(forKey: SettingsStore.Keys.themePreference)
        let previousAppearance = NSApplication.shared.appearance
        let previousLanguage = environment["PICHI_INTERFACE_LANGUAGE"]
        setenv("PICHI_INTERFACE_LANGUAGE", "ru", 1)
        defer {
            settings.themePreference = previousTheme
            settings.defaults.set(previousThemeValue, forKey: SettingsStore.Keys.themePreference)
            NSApplication.shared.appearance = previousAppearance
            if let previousLanguage { setenv("PICHI_INTERFACE_LANGUAGE", previousLanguage, 1) }
            else { unsetenv("PICHI_INTERFACE_LANGUAGE") }
        }
        XCTAssertTrue(fixture.hasPrefix("/") && output.hasPrefix("/"))
        let directory = URL(fileURLWithPath: output, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = MeetingSessionDateCodec.decodingStrategy
        let source = try decoder.decode(MeetingSession.self, from: Data(contentsOf: URL(fileURLWithPath: fixture)))
        let start = ProcessInfo.processInfo.systemUptime
        let projection = try await MeetingResultTranscriptProjection.make(for: source)
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        let rows = projection.rows(matching: .init(source), includeEchoes: false)
        XCTAssertFalse(rows.isEmpty)
        XCTAssertLessThan(rows.count, source.transcriptSegments.count)
        let memberIDs = rows.flatMap(\.memberIDs)
        XCTAssertEqual(memberIDs.count, Set(memberIDs).count, "Reading rows must not duplicate source words")
        XCTAssertEqual(Set(rows.flatMap(\.memberIDs)), Set(MeetingTranscriptExporter.displayParagraphs(
            for: source.transcriptSegments.filter { !$0.isEcho }.sorted { ($0.start, $0.end) < ($1.start, $1.end) },
            in: source).flatMap { $0.segments.map(\.id) }))
        let audit: [String: Any] = ["sessionID": source.id.uuidString, "sourceSegments": source.transcriptSegments.count,
            "readingRows": rows.count, "memberCount": rows.reduce(0) { $0 + $1.memberIDs.count },
            "singleWordRows": rows.filter { $0.paragraph.text.split(whereSeparator: \.isWhitespace).count == 1 }.count,
            "fullProjectionSeconds": elapsed, "coverageDetails": MeetingTranscriptExporter.coverageDetails(in: source).map {
                ["seconds": $0.omittedSeconds, "intervals": $0.intervalCount] as [String: Any]
            }]
        try JSONSerialization.data(withJSONObject: audit, options: [.prettyPrinted, .sortedKeys])
            .write(to: directory.appendingPathComponent("projection.json"), options: .atomic)
        try MeetingTranscriptExporter.text(for: source)
            .write(to: directory.appendingPathComponent("readable-transcript.txt"), atomically: true, encoding: .utf8)
        let hold = min(180, max(0, Int(environment["PICHI_TRANSCRIPT_READING_HOLD_SECONDS"] ?? "0") ?? 0))
        let previousPolicy = NSApplication.shared.activationPolicy()
        NSApplication.shared.setActivationPolicy(.regular)
        defer { NSApplication.shared.setActivationPolicy(previousPolicy) }
        for (label, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
            settings.themePreference = scheme == .light ? .light : .dark
            NSApplication.shared.appearance = NSAppearance(named: scheme == .light ? .aqua : .darkAqua)
            let content = AdaptiveAppTheme(accent: SettingsStore.shared.accentColor) {
                MeetingResultCanvas(session: source, isQuiescent: true, canUndo: false,
                    // A preview never saves notes; the source session stays unchanged.
                    notes: MeetingNotesModel { _, _ in throw CancellationError() },
                    onCopyTranscript: { _, _ in true }, onExportTranscript: { _, _, _ in },
                    onReassignSegments: { _, _ in }, onEditTranscriptSegments: { _, _ in nil },
                    onNameUnknownSegment: { _, _ in }, onUndo: { false }, onRenameSession: { _ in },
                    onAssignSpeakers: { _ in nil }, onClose: nil)
                .environment(\.locale, Locale(identifier: "ru"))
                .preferredColorScheme(scheme)
            }.environment(\.colorScheme, scheme)
            let host = NSHostingView(rootView: content)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 850),
                styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.title = "Transcript paragraph audit - \(label)"
            window.appearance = NSAppearance(named: scheme == .light ? .aqua : .darkAqua)
            host.appearance = window.appearance
            window.contentView = host
            window.center()
            window.makeKeyAndOrderFront(nil)
            NSApplication.shared.activate(ignoringOtherApps: true)
            defer { window.contentView = nil; window.close() }
            // The actual view owns a separate cancellable projection. External native capture
            // verifies real composited pixels; caching a layer-backed hosting view is not proof.
            for _ in 0..<20 {
                try await Task.sleep(for: .milliseconds(100))
                host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            }
            let reviewToken = UUID().uuidString
            try JSONSerialization.data(withJSONObject: ["phase": label, "pid": ProcessInfo.processInfo.processIdentifier,
                "window": window.title, "reviewToken": reviewToken], options: [.prettyPrinted])
                .write(to: directory.appendingPathComponent("ready.json"), options: .atomic)
            if environment["PICHI_TRANSCRIPT_READING_REVIEW"] == "1" {
                // Native capture/review is external to this test. Only an acknowledgement
                // for this exact window generation may advance the light/dark sequence.
                let acknowledgement = directory.appendingPathComponent("\(label)-reviewed.json")
                let deadline = ProcessInfo.processInfo.systemUptime + 600
                var accepted = false
                while window.isVisible, ProcessInfo.processInfo.systemUptime < deadline {
                    if let data = try? Data(contentsOf: acknowledgement),
                       let review = try? JSONSerialization.jsonObject(with: data) as? [String: String],
                       review["reviewToken"] == reviewToken, review["phase"] == label,
                       let frameHash = review["frameSHA256"], frameHash.count == 64,
                       frameHash.allSatisfy({ $0.isHexDigit }) {
                        accepted = true
                        break
                    }
                    try await Task.sleep(for: .milliseconds(200))
                }
                XCTAssertTrue(accepted, "Native frame must be captured and reviewed before advancing")
            } else if hold > 0 {
                let deadline = ProcessInfo.processInfo.systemUptime + Double(hold)
                while window.isVisible, ProcessInfo.processInfo.systemUptime < deadline {
                    try await Task.sleep(for: .milliseconds(200))
                }
            }
            window.contentView = nil
            window.close()
        }
    }

    @MainActor
    func testLeavingThePageCancelsItsFirstFrame() async throws {
        var calls = 0
        let host = PichiMeetingUIHost(FirstDrawObserver { calls += 1 }, size: NSSize(width: 400, height: 300))
        defer { host.close() }
        host.view.layoutSubtreeIfNeeded()
        let frame = try XCTUnwrap(host.descendants(FirstDrawObserver.Frame.self).first)
        frame.draw(.zero)
        FirstDrawObserver.dismantleNSView(frame, coordinator: ())
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        XCTAssertEqual(calls, 0)
    }

    @MainActor
    func testEndBeforeTheFirstFrameReachesTheLastParagraph() async throws {
        let entries = (0..<24).map { MeetingResultTranscriptProjection.Document.Entry(rowIndex: $0, id: UUID(), text: "Line \($0)") }
        let host = PichiMeetingUIHost(TranscriptPage {
            MeetingTranscriptPageRows(entries: entries, spacing: 6, needsWholePage: false) { entry in
                DictionarySelectableTranscript(text: NSAttributedString(string: entry.text), onCorrect: nil)
                    .frame(width: 330, height: 54)
            }
        }.pageKeysReachItsEnds(lastRow: nil as Int?), size: NSSize(width: 400, height: 260))
        defer { host.close() }
        host.view.layoutSubtreeIfNeeded()
        let frame = try XCTUnwrap(host.descendants(FirstDrawObserver.Frame.self).first)
        let draw = frame.action
        frame.action = nil
        let initial = host.descendants(DictionarySelectableTextView.self)
        XCTAssertEqual(initial.count, 8)
        let editor = try XCTUnwrap(initial.first)
        let scroll = try XCTUnwrap(editor.enclosingScrollView)
        let document = try XCTUnwrap(scroll.documentView)
        let height = document.bounds.height
        let ends = try XCTUnwrap(editor.pageEnds)
        // Both End and Command-Down take this path. Hold the ordinary first-draw append back.
        ends.lead(to: .bottom)
        let reached = await host.settle(atMost: 2) {
            host.descendants(DictionarySelectableTextView.self).count == entries.count
                && abs(scroll.documentVisibleRect.maxY - document.bounds.maxY) < 2
        }
        XCTAssertTrue(reached)
        XCTAssertGreaterThan(document.bounds.height, height * 2)
        draw?()
        await host.settle(timeout: 0.1)
        XCTAssertEqual(scroll.documentVisibleRect.maxY, document.bounds.maxY, accuracy: 2)
        ends.lead(to: .top)
        let home = await host.settle(atMost: 2) { scroll.documentVisibleRect.minY < 2 }
        XCTAssertTrue(home)
    }

    @MainActor
    func testDrawingTheRestOfTheSamePageKeepsItsSelectionAndScrollPosition() async throws {
        let entries = (0..<24).map { MeetingResultTranscriptProjection.Document.Entry(rowIndex: $0, id: UUID(), text: "Line \($0)") }
        func page(whole: Bool) -> some View {
            ScrollView {
                MeetingTranscriptPageRows(entries: entries, spacing: 6, needsWholePage: whole) { entry in
                    DictionarySelectableTranscript(text: NSAttributedString(string: entry.text), onCorrect: nil)
                        .frame(width: 330, height: 54)
                }
            }
        }
        let size = NSSize(width: 400, height: 260)
        let host = PichiMeetingUIHost(page(whole: false), size: size)
        defer { host.close() }
        host.view.layoutSubtreeIfNeeded()
        let initial = host.descendants(DictionarySelectableTextView.self)
        XCTAssertEqual(initial.count, 8)
        let editor = try XCTUnwrap(initial.first { $0.string == "Line 3" })
        let scroll = try XCTUnwrap(editor.enclosingScrollView)
        let selection = NSRange(location: 1, length: 2)
        editor.setSelectedRange(selection)
        scroll.documentView?.scroll(NSPoint(x: 0, y: 90))
        let offset = scroll.contentView.bounds.minY
        XCTAssertGreaterThan(offset, 0)
        let complete = await host.settle { host.descendants(DictionarySelectableTextView.self).count == entries.count }
        XCTAssertTrue(complete)
        XCTAssertTrue(host.descendants(DictionarySelectableTextView.self).contains { $0 === editor })
        XCTAssertEqual(editor.selectedRange(), selection)
        XCTAssertEqual(scroll.contentView.bounds.minY, offset, accuracy: 1)

        let following = PichiMeetingUIHost(page(whole: true), size: size)
        defer { following.close() }
        following.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(following.descendants(DictionarySelectableTextView.self).count, entries.count)
    }

    @MainActor
    func testAReadOnlySelectionAndSearchRevealBelongToOneParagraph() async throws {
        let search = TranscriptSearch("needle")
        let value = String(repeating: "some words\n", count: 35) + "needle"
        let host = PichiMeetingUIHost(ScrollView {
            DictionarySelectableTranscript(text: NSAttributedString(string: value), interactionIdentity: "first", onCorrect: nil)
                .frame(width: 300)
        }, size: NSSize(width: 330, height: 160))
        defer { host.close() }
        host.view.layoutSubtreeIfNeeded()
        let view = try XCTUnwrap(host.descendants(DictionarySelectableTextView.self).first)
        let scroll = try XCTUnwrap(view.enclosingScrollView)
        let selected = NSRange(location: 1, length: 3)
        view.setSelectedRange(selected)
        view.updateDisplayedText(NSAttributedString(string: value + "."))
        XCTAssertEqual(view.selectedRange(), selected)
        view.show(search)
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        XCTAssertGreaterThan(scroll.contentView.bounds.minY, 0)
        view.configureInlineEditing(
            enabled: false,
            identity: "next",
            accentColor: .controlAccentColor,
            backgroundColor: .textBackgroundColor,
            textColor: .textColor
        )
        view.updateDisplayedText(NSAttributedString(string: value + "!"))
        XCTAssertEqual(view.selectedRange(), NSRange(location: 0, length: 0))
        XCTAssertFalse(view.searchedRanges.isEmpty)
        scroll.documentView?.scroll(.zero)
        try await Task.sleep(for: .milliseconds(180))
        XCTAssertEqual(scroll.contentView.bounds.minY, 0, accuracy: 1)
    }

    @MainActor
    func testTwoPendingCorrectionsOnSuccessivePagesNeverClaimEachOthersField() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let count = MeetingResultTranscriptProjection.Document.maximumRowsPerPage
        let lines = (0...count).map { "Remark \($0)." }
        let session = PichiMeetingUIFixtures.wordByWord(PichiMeetingUIFixtures.withTranscript(
            PichiMeetingUIFixtures.session("Review", state: .completed), texts: lines))
        var saves = [CheckedContinuation<String?, Never>]()
        var lost = [String]()
        let page = MeetingResultCanvas(
            session: session,
            isQuiescent: true,
            canUndo: false,
            notes: MeetingNotesModel { _, _ in throw CancellationError() },
            onCopyTranscript: { _, _ in true },
            onExportTranscript: { _, _, _ in },
            onReassignSegments: { _, _ in },
            onEditTranscriptSegments: { _, _ in await withCheckedContinuation { saves.append($0) } },
            onLoseDraft: { lost.append($0) },
            onNameUnknownSegment: { _, _ in },
            onUndo: { false },
            onRenameSession: { _ in },
            onAssignSpeakers: { _ in nil },
            onClose: nil
        )
        let host = PichiMeetingUIHost(page, size: NSSize(width: 1000, height: 700))
        defer { saves.forEach { $0.resume(returning: nil) }; host.close() }
        func editor(_ row: Int) async throws -> DictionarySelectableTextView {
            await host.settle { host.transcript(showing: lines[row]) != nil }
            return try XCTUnwrap(host.transcript(showing: lines[row]))
        }
        func submit(_ text: DictionarySelectableTextView, _ replacement: String) async throws {
            let before = saves.count
            try host.type(replacement, into: try await host.openCorrection(of: "Remark", in: text))
            XCTAssertTrue(text.commitInlineEdit())
            let started = await host.settle { saves.count == before + 1 }
            XCTAssertTrue(started)
        }
        func turn(_ direction: String) throws {
            let button = try XCTUnwrap(AccessibilityTree.element("meeting-transcript-page-" + direction, under: host.view))
            XCTAssertEqual(TranscriptAccessibility.isEnabled(button), true)
            AccessibilityTree.press(button)
        }

        let first = try await editor(0)
        try await submit(first, "Earlier")
        try turn("next")
        let second = try await editor(count)
        XCTAssertTrue(first === second)
        try await submit(second, "Later")
        guard saves.count == 2 else { return XCTFail("Both saves must be outstanding") }
        saves.removeFirst().resume(returning: "Refused first")
        await host.settle { !lost.isEmpty }
        XCTAssertEqual(lost, [AppLocalization.format("“%@” was not saved. %@", "Earlier", "Refused first")])
        XCTAssertFalse(second.isFieldOpen)
        XCTAssertTrue(second.string.contains("Later"))
        saves.removeFirst().resume(returning: nil)
        await host.settle(timeout: 0.1)
        try turn("back")
        let returned = try await editor(0)
        XCTAssertTrue(AccessibilityTree.texts(under: host.view).contains { $0.contains("Earlier") })
        XCTAssertTrue(returned.beginInlineEdit(range: NSRange(location: 0, length: 6)))
        returned.cancelInlineEdit()
        try turn("next")
        let next = try await editor(count)
        XCTAssertTrue(next.beginInlineEdit(range: NSRange(location: 0, length: 6)))
        next.cancelInlineEdit()
    }

    @MainActor
    func testARefusedCorrectionWaitsForTheParagraphCorrectedMeanwhileAndKeepsThePage() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let count = MeetingResultTranscriptProjection.Document.maximumRowsPerPage
        let lines = (0...count).map { "Remark \($0)." }
        let session = PichiMeetingUIFixtures.wordByWord(PichiMeetingUIFixtures.withTranscript(
            PichiMeetingUIFixtures.session("Review", state: .completed), texts: lines))
        var saves = [CheckedContinuation<String?, Never>]()
        var lost = [String]()
        let page = MeetingResultCanvas(
            session: session,
            isQuiescent: true,
            canUndo: false,
            notes: MeetingNotesModel { _, _ in throw CancellationError() },
            onCopyTranscript: { _, _ in true },
            onExportTranscript: { _, _, _ in },
            onReassignSegments: { _, _ in },
            onEditTranscriptSegments: { _, _ in await withCheckedContinuation { saves.append($0) } },
            onLoseDraft: { lost.append($0) },
            onNameUnknownSegment: { _, _ in },
            onUndo: { false },
            onRenameSession: { _ in },
            onAssignSpeakers: { _ in nil },
            onClose: nil
        )
        let host = PichiMeetingUIHost(page, size: NSSize(width: 1000, height: 700))
        defer { saves.forEach { $0.resume(returning: nil) }; host.close() }
        func editor(_ row: Int) async throws -> DictionarySelectableTextView {
            await host.settle { host.transcript(showing: lines[row]) != nil }
            return try XCTUnwrap(host.transcript(showing: lines[row]))
        }
        func submit(_ text: DictionarySelectableTextView, _ replacement: String) async throws {
            let before = saves.count
            try host.type(replacement, into: try await host.openCorrection(of: "Remark", in: text))
            XCTAssertTrue(text.commitInlineEdit())
            let started = await host.settle { saves.count == before + 1 }
            XCTAssertTrue(started)
        }
        func canTurn() -> Bool {
            AccessibilityTree.element("meeting-transcript-page-next", under: host.view).map(TranscriptAccessibility.isEnabled) == true
        }

        let first = try await editor(0)
        try await submit(first, "Earlier")
        let second = try await editor(1)
        XCTAssertFalse(first === second)
        // The first field is still there while its words are stored, so the second one is asked for by its paragraph.
        host.doubleClick(try host.point(of: "Remark", in: second))
        await host.settle { second.inlineEditor != nil }
        try host.type("Later", into: try XCTUnwrap(second.inlineEditor))
        saves.removeFirst().resume(returning: "Refused first")
        await host.settle(timeout: 0.2)
        XCTAssertTrue(first.isFieldOpen)
        XCTAssertTrue(second.isFieldOpen)
        XCTAssertTrue(second.commitInlineEdit())
        await host.settle { saves.count == 1 }
        guard saves.count == 1 else { return XCTFail("The second correction was not sent") }
        saves.removeFirst().resume(returning: nil)
        await host.settle(timeout: 0.2)
        XCTAssertTrue(first.isFieldOpen, "The refused words are still there to be sent again")
        XCTAssertEqual(first.inlineEditor?.stringValue, "Earlier")
        XCTAssertFalse(canTurn(), "A page turn would drop them")
        first.cancelInlineEdit()
        let freed = await host.settle { canTurn() }
        XCTAssertTrue(freed)
        XCTAssertTrue(lost.isEmpty)
    }

    /// Integration: the hosted result screen lays out one bounded page of a long turn, with an exact
    /// document height, instead of the whole transcript in a lazily estimated stack. Pressing Back and
    /// Next is covered by the navigation unit tests: SwiftUI exposes no native control for them here.
    @MainActor
    func testHostedResultLaysOutOneBoundedPageOfLongTranscript() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        var source = self.session()
        let prototype = source.transcriptSegments[0]
        source.transcriptSegments = (0..<1800).map { index in
            var word = prototype
            word.id = UUID()
            word.text = "слово\(index)"
            word.start = .init(value: Int64(index), timescale: 10)
            word.end = .init(value: Int64(index + 1), timescale: 10)
            word.nativeUnitID = "fixture-\(index)"
            word.nativeTiming = .init(start: Double(index) / 10, end: Double(index + 1) / 10)
            return word
        }
        let projection = try await self.projection(source)
        let document = try XCTUnwrap(projection.document(matching: .init(source), includeEchoes: false))
        XCTAssertGreaterThan(document.pages.count, 2)

        let host = NSHostingView(rootView: AdaptiveAppTheme(accent: SettingsStore.shared.accentColor) {
            MeetingResultCanvas(
                session: source,
                isQuiescent: true,
                canUndo: false,
                // A preview never saves notes; the source session stays unchanged.
                notes: MeetingNotesModel { _, _ in throw CancellationError() },
                onCopyTranscript: { _, _ in true },
                onExportTranscript: { _, _, _ in },
                onReassignSegments: { _, _ in },
                onEditTranscriptSegments: { _, _ in nil },
                onNameUnknownSegment: { _, _ in },
                onUndo: { false },
                onRenameSession: { _ in },
                onAssignSpeakers: { _ in nil },
                onClose: nil
            )
        })
        let window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 900, height: 700),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        // Order the host without taking focus from the active application.
        window.orderBack(nil)
        defer { window.contentView = nil; window.close() }

        func descendants() -> [NSView] {
            var views = [host as NSView], found = [NSView]()
            while let view = views.popLast() { found.append(view); views.append(contentsOf: view.subviews) }
            return found
        }
        // SwiftUI draws Text without NSTextField subviews. Each laid-out row exposes its
        // accessibility label "time, speaker, text", so the rows read back what is on screen.
        func renderedText() -> [String] {
            var pending: [NSObject] = [host], found: [String] = []
            while let node = pending.popLast() {
                if let label = TranscriptAccessibility.string(node, "accessibilityLabel"), label.contains("слово") {
                    let parts = label.split(separator: ",", maxSplits: 2, omittingEmptySubsequences: false)
                    if parts.count == 3 { found.append(parts[2].trimmingCharacters(in: .whitespaces)) }
                }
                pending.append(contentsOf: TranscriptAccessibility.children(of: node).reversed())
            }
            return found
        }
        func documentHeight() -> CGFloat {
            descendants().compactMap { ($0 as? NSScrollView)?.documentView?.frame.height }.max() ?? 0
        }
        // Accessibility labels drop the space a page keeps after its last word.
        func shown(_ page: Int) -> [String] { document.pages[page].map { $0.text.trimmingCharacters(in: .whitespaces) } }
        let firstPage = shown(0)
        let deadline = ProcessInfo.processInfo.systemUptime + 10
        repeat {
            try await Task.sleep(for: .milliseconds(50))
            host.layoutSubtreeIfNeeded()
        } while renderedText() != firstPage && ProcessInfo.processInfo.systemUptime < deadline

        XCTAssertEqual(renderedText(), firstPage, "Only the first page of the transcript is laid out")
        XCTAssertLessThanOrEqual(renderedText().reduce(0) { $0 + $1.count },
                                 MeetingResultTranscriptProjection.Document.maximumCharactersPerPage)
        XCTAssertFalse(renderedText().joined().contains(document.pages[1][0].text))
        let height = documentHeight()
        XCTAssertGreaterThan(height, 0)
        for _ in 0..<5 {
            try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(documentHeight(), height, "A laid-out page has an exact height, not a lazy estimate")
        }

        // The pager buttons are the only way to the rest of the text: press them as a user would.
        func control(_ identifier: String) -> NSObject? {
            var pending: [NSObject] = [host]
            while let node = pending.popLast() {
                if TranscriptAccessibility.string(node, "accessibilityIdentifier") == identifier { return node }
                pending.append(contentsOf: TranscriptAccessibility.children(of: node))
            }
            return nil
        }
        func press(_ identifier: String, expecting page: [String]) async throws {
            let button = try XCTUnwrap(control(identifier), identifier)
            XCTAssertEqual(TranscriptAccessibility.isEnabled(button), true, identifier)
            TranscriptAccessibility.press(button)
            let deadline = ProcessInfo.processInfo.systemUptime + 10
            repeat {
                try await Task.sleep(for: .milliseconds(50))
                host.layoutSubtreeIfNeeded()
            } while renderedText() != page && ProcessInfo.processInfo.systemUptime < deadline
            XCTAssertEqual(renderedText(), page, identifier)
        }
        XCTAssertEqual(control("meeting-transcript-page-back").flatMap(TranscriptAccessibility.isEnabled), false, "The first page has no previous page")
        let scroll = try XCTUnwrap(descendants().compactMap { $0 as? NSScrollView }.max {
            ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0)
        })
        let initialOffset = scroll.contentView.bounds.minY
        scroll.documentView?.scroll(NSPoint(x: 0, y: initialOffset + 250))
        XCTAssertGreaterThan(scroll.contentView.bounds.minY, initialOffset + 50)
        let editors = Set(descendants().compactMap { $0 as? DictionarySelectableTextView }.map(ObjectIdentifier.init))
        try await press("meeting-transcript-page-next", expecting: shown(1))
        let updated = Set(descendants().compactMap { $0 as? DictionarySelectableTextView }.map(ObjectIdentifier.init))
        XCTAssertFalse(editors.isDisjoint(with: updated), "A page turn updates the mounted text view")
        XCTAssertEqual(scroll.contentView.bounds.minY, initialOffset, accuracy: FluidPageLayout.inset + 1)
        XCTAssertFalse(renderedText().joined().contains(firstPage[0]), "Next replaces the page instead of appending it")
        try await press("meeting-transcript-page-back", expecting: firstPage)
    }
}

/// SwiftUI exposes its rows and buttons to AppKit accessibility as objects under the hosting
/// view that answer the informal NSAccessibility methods, as assistive apps read them.
@MainActor
private enum TranscriptAccessibility {
    static func string(_ node: NSObject, _ name: String) -> String? {
        let selector = NSSelectorFromString(name)
        guard node.responds(to: selector) else { return nil }
        return node.perform(selector)?.takeUnretainedValue() as? String
    }

    static func children(of node: NSObject) -> [NSObject] {
        let selector = NSSelectorFromString("accessibilityChildren")
        guard node.responds(to: selector), let children = node.perform(selector)?.takeUnretainedValue() as? [Any] else { return [] }
        return children.compactMap { $0 as? NSObject }
    }

    static func isEnabled(_ element: NSObject) -> Bool? {
        guard element.responds(to: NSSelectorFromString("isAccessibilityEnabled")) else { return nil }
        return element.value(forKey: "accessibilityEnabled") as? Bool
    }

    static func press(_ element: NSObject) {
        let selector = NSSelectorFromString("accessibilityPerformPress")
        guard element.responds(to: selector) else { return XCTFail("The element cannot be pressed") }
        _ = element.perform(selector)
    }
}
