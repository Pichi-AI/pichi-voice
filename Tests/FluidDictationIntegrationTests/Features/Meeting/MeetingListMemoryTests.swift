@testable import FluidVoice_Debug
import Foundation
import XCTest

/// The Mac keeps the list of saved meetings without their transcripts and reads one when its meeting is opened.
/// What the list shows, finds and does stays the same, and a meeting without its words never replaces the stored one.
@MainActor
final class MeetingListMemoryTests: XCTestCase {
    private struct Refused: Error {}
    private var directory = URL(fileURLWithPath: "/")

    override func setUp() async throws {
        try await super.setUp()
        self.directory = PichiMeetingUIFixtures.temporaryDirectory("MeetingListMemoryTests")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: self.directory)
        try await super.tearDown()
    }

    private func meeting(_ title: String = "Review", texts: [String] = ["one", "two", "three"], minutesAgo: Double = 10) -> MeetingSession {
        var meeting = PichiMeetingUIFixtures.withTranscript(PichiMeetingUIFixtures.withFinalizedAudio(
            PichiMeetingUIFixtures.session(title, state: .completed, startedAt: Date(timeIntervalSince1970: 1_700_000_000 - minutesAgo * 60))), texts: texts)
        meeting.profileOwnership = .guest
        return meeting
    }

    private func words(_ session: MeetingSession?) -> [String]? { session?.transcriptSegments.map(\.text) }
    private func shown(_ meeting: MeetingSession, in snapshot: MeetingHistorySnapshot) -> MeetingSession? {
        snapshot.sessions.first { $0.id == meeting.id }
    }

    private func held(_ snapshot: MeetingHistorySnapshot) -> [MeetingSessionID] {
        snapshot.sessions.filter { !$0.transcriptSegments.isEmpty }.map(\.id)
    }

    private func wait(_ message: String = "", until condition: () async -> Bool, line: UInt = #line) async {
        let deadline = ContinuousClock.now + .seconds(10)
        while await !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        let isMet = await condition()
        XCTAssertTrue(isMet, message, line: line)
    }

    /// Reads that wait until the test lets each go.
    private actor Reads {
        private var waiting: [(id: MeetingSessionID, done: CheckedContinuation<MeetingSession?, any Error>)] = []
        private(set) var asked: [MeetingSessionID] = []

        func read(_ id: MeetingSessionID) async throws -> MeetingSession? {
            self.asked.append(id)
            return try await withCheckedThrowingContinuation { self.waiting.append((id, $0)) }
        }

        func finish(_ id: MeetingSessionID, with result: Result<MeetingSession?, any Error>) {
            let index = self.waiting.firstIndex { $0.id == id }
            if let index { self.waiting.remove(at: index).done.resume(with: result) }
        }
    }

    // MARK: - The value

    func testAListedMeetingTellsTheListWhatTheWholeOneDid() throws {
        var meeting = self.meeting(texts: ["Budget first.", "Echo of it.", "Agreed."])
        meeting.transcriptSegments[1].isLikelyEcho = true
        meeting.notes = "Call the contractor"
        let silent = MeetingSessionSpeaker(id: UUID(), displayName: "Speaker 3", diarizationClusterID: nil, trackKind: .microphone,
                                    isLocalUser: false, identityCandidates: [])
        meeting.speakers.append(silent)
        let listed = meeting.listed
        XCTAssertTrue(listed.needsTranscript)
        XCTAssertEqual(listed.transcriptSegments, [])
        XCTAssertEqual(listed.listed, listed)
        XCTAssertEqual(listed.segmentCount, 3)
        XCTAssertEqual(listed.hasTextToExport, meeting.hasTextToExport)
        XCTAssertEqual(listed.readableSpeakers, meeting.readableSpeakers)
        XCTAssertEqual(listed.duration, meeting.duration)

        // Only echoes: nothing to copy, though there are segments.
        for index in meeting.transcriptSegments.indices { meeting.transcriptSegments[index].isLikelyEcho = true }
        XCTAssertFalse(meeting.hasTextToExport)
        XCTAssertFalse(meeting.listed.hasTextToExport)
        XCTAssertEqual(meeting.listed.readableSpeakers, meeting.readableSpeakers)

        // A meeting without a transcript has nothing to read.
        meeting.transcriptSegments = []
        XCTAssertEqual(meeting.listed, meeting)
        XCTAssertFalse(meeting.listed.needsTranscript)
    }

    func testDigestPreservesEmptyRowsAndOnlyCountsSpeakersOnceTheyHaveReadableContent() {
        var rows = self.meeting(texts: ["", "Echo", "…", "Unassigned", "Ёлка", "●", "again", ""]).transcriptSegments
        rows[1].isLikelyEcho = true
        rows[3].speakerID = nil
        rows[5].containsPrivacyReplacement = true
        let first = MeetingTranscriptDigest(Array(rows.prefix(4)))
        XCTAssertTrue(first.hasText)
        XCTAssertEqual(first.text, ["", "…", "Unassigned"].joined(separator: MeetingTranscriptDigest.separator))
        XCTAssertTrue(first.heardSpeakerIDs.isEmpty)
        let all = MeetingTranscriptDigest(rows)
        XCTAssertEqual(all.text, ["", "…", "Unassigned", "Ёлка", "●", "again", ""].joined(separator: MeetingTranscriptDigest.separator))
        XCTAssertEqual(all.heardSpeakerIDs, Set(rows.compactMap(\.speakerID)), "The privacy mask is the second speaker's only readable row")
        XCTAssertEqual(all.segmentCount, rows.count)
        let blank = MeetingTranscriptDigest([rows[0]])
        XCTAssertTrue(blank.hasText, "A non-echo row is exportable even when its correction left it empty")
        XCTAssertEqual(blank.text, "")
    }

    func testMergedSpeakersAreHeardInAListedMeeting() {
        var meeting = self.meeting()
        let target = MeetingSessionSpeaker(id: UUID(), displayName: "Speaker 9", diarizationClusterID: nil, trackKind: .microphone,
                                    isLocalUser: false, identityCandidates: [])
        meeting.speakers.append(target)
        meeting.speakers[1].mergedIntoSpeakerID = target.id
        XCTAssertTrue(meeting.readableSpeakers.contains { $0.id == target.id })
        XCTAssertEqual(meeting.listed.readableSpeakers, meeting.readableSpeakers)
    }

    func testSearchFindsTheSameMeetingsWithoutTheirTranscripts() {
        var echoed = self.meeting("Echoed", texts: ["Public words", "A secret"])
        echoed.transcriptSegments[1].isLikelyEcho = true
        echoed.transcriptSegments[0].originalText = "secret before redaction"
        let meetings = [self.meeting("Budget", texts: ["Обсудили бюджет на квартал.", "Это всё."]), echoed,
                        self.meeting("Accents", texts: ["The café is closed", "today"])]
        for query in ["БЮДЖЕТ", "квартал", "квартал. Это", "secret", "cafe", "closed today", "closedtoday", "words", "  all ", "", "o"] {
            XCTAssertEqual(MeetingListSearch.transcriptMatches(query, in: meetings.map(\.listed)),
                           MeetingListSearch.transcriptMatches(query, in: meetings), query)
        }
    }

    /// A failed meeting that has a transcript is transcribed again as it was, not in the language that failed.
    func testARetryFromTheListTakesTheLanguageItTookBefore() {
        var meeting = self.meeting()
        meeting.processingAttempts = [.init(id: UUID(), startedAt: Date(), completedAt: nil, stage: .pending, pipelineVersion: 1, asrProvider: nil,
                                            asrModel: nil, languageCode: "de", diarizationModel: nil, lastCompletedTrackID: nil, errorCode: "failed")]
        XCTAssertNil(MeetingRetranscriptionLanguage.failedAttemptLanguage(for: meeting))
        XCTAssertNil(MeetingRetranscriptionLanguage.failedAttemptLanguage(for: meeting.listed))
        meeting.transcriptSegments = []
        XCTAssertEqual(MeetingRetranscriptionLanguage.failedAttemptLanguage(for: meeting.listed), "de")
    }

    // MARK: - No meeting is saved without its transcript

    func testNothingWritesAMeetingWithoutItsTranscript() async throws {
        let store = MeetingSessionStore(rootDirectory: self.directory)
        let meeting = self.meeting()
        try await store.create(meeting)
        let file = self.directory.appendingPathComponent(meeting.id.uuidString).appendingPathComponent("session.json")
        let before = try Data(contentsOf: file)
        var listed = meeting.listed
        listed.title = "Renamed"
        XCTAssertThrowsError(try listed.validateForPersistence()) { XCTAssertEqual($0 as? MeetingDomainError, .transcriptNotLoaded) }
        XCTAssertThrowsError(try JSONEncoder().encode(listed), "No other file can be made of it either")
        for write in [{ try await store.save($0) }, { try await store.create($0) }] as [(MeetingSession) async throws -> Void] {
            do {
                try await write(listed)
                XCTFail("The stored transcript would be lost")
            } catch let error as MeetingDomainError {
                XCTAssertEqual(error, .transcriptNotLoaded)
            }
        }
        XCTAssertEqual(try Data(contentsOf: file), before)
        for format in [MeetingTranscriptExportFormat.text, .markdown, .json] {
            do {
                _ = try await MeetingTranscriptionView.transcriptFile(of: listed, format: format, includeEchoes: true)
                XCTFail("There is no transcript to export")
            } catch { XCTAssertEqual(error as? MeetingDomainError, .transcriptNotLoaded) }
        }
        // The whole one is written, and nothing about lists is in its file.
        XCTAssertFalse(String(decoding: before, as: UTF8.self).contains("transcriptDigest"))
        let reloaded = try await store.loadTranscript(id: meeting.id)
        XCTAssertEqual(self.words(reloaded), ["one", "two", "three"])
    }

    /// The list hands the coordinator its light value. Every action reads the stored meeting again.
    func testActionsOfTheListKeepTheStoredTranscript() async throws {
        let store = MeetingSessionStore(rootDirectory: self.directory)
        let meeting = self.meeting()
        try await store.create(meeting)
        let coordinator = try PichiMeetingUICoordinators.make(store: store)
        let snapshot = MeetingHistorySnapshot(store: store)
        await snapshot.refresh()
        let row = try XCTUnwrap(self.shown(meeting, in: snapshot))
        XCTAssertTrue(row.needsTranscript)

        let title = try XCTUnwrap(snapshot.showTitle("Renamed", for: row.id))
        XCTAssertEqual(self.shown(meeting, in: snapshot)?.displayTitle, "Renamed", "At once")
        try await snapshot.saveTitle(title) { try await coordinator.renameSession(sessionID: row.id, to: "Renamed") }
        XCTAssertEqual(self.shown(meeting, in: snapshot)?.displayTitle, "Renamed")
        XCTAssertEqual(self.held(snapshot), [], "A rename brings no transcript into the list")
        _ = try await coordinator.deleteAudio(sessionID: row.id)
        let stored = try await store.loadTranscript(id: meeting.id)
        XCTAssertEqual(stored?.title, "Renamed")
        XCTAssertNotNil(stored?.retention.audioDeletedAt)
        XCTAssertEqual(stored?.transcriptSegments, meeting.transcriptSegments)
    }

    func testAnExportFromTheListHasTheWholeTranscriptAsTheScreenShowsIt() async throws {
        let store = MeetingSessionStore(rootDirectory: self.directory)
        let meeting = self.meeting(texts: ["Hello there.", "Let us start."])
        try await store.create(meeting)
        let snapshot = MeetingHistorySnapshot(store: store)
        await snapshot.refresh()
        _ = try XCTUnwrap(snapshot.showTitle("Typed just now", for: meeting.id))
        let row = try XCTUnwrap(self.shown(meeting, in: snapshot))
        let whole = try await snapshot.withTranscript(row)
        XCTAssertEqual(whole.transcriptSegments, meeting.transcriptSegments)
        XCTAssertEqual(whole.title, "Typed just now")
        let kept = snapshot.edited(meeting)
        for format in [MeetingTranscriptExportFormat.text, .markdown, .json] {
            // The same file as from a meeting that never left the memory.
            let file = try await MeetingTranscriptionView.transcriptFile(of: whole, format: format, includeEchoes: false)
            let same = try await MeetingTranscriptionView.transcriptFile(of: kept, format: format, includeEchoes: false)
            XCTAssertEqual(file, same, "\(format)")
            XCTAssertTrue(String(decoding: file, as: UTF8.self).contains("Let us start"), "\(format)")
        }
        XCTAssertEqual(self.held(snapshot), [], "The export keeps nothing")
        try await store.delete(id: meeting.id)
        do {
            _ = try await snapshot.withTranscript(row)
            XCTFail("There is nothing to export")
        } catch { XCTAssertEqual(error as? MeetingDomainError, .transcriptNotLoaded) }
    }

    // MARK: - What is held

    func testALongLibraryHoldsOnlyTheOpenTranscript() async throws {
        let store = MeetingSessionStore(rootDirectory: self.directory)
        let texts = (0..<3000).map { "Synthetic word \($0)" }
        let base = self.meeting(texts: texts)
        var ids: [MeetingSessionID] = []
        for index in 0..<90 {
            var meeting = base
            meeting.id = UUID()
            meeting.startedAt = base.startedAt.addingTimeInterval(Double(-index * 3600))
            meeting.endedAt = meeting.startedAt.addingTimeInterval(1800)
            try await store.create(meeting)
            ids.append(meeting.id)
        }
        let snapshot = MeetingHistorySnapshot(store: store)
        await snapshot.refresh()
        func held() async -> (list: Int, store: Int) {
            (snapshot.sessions.reduce(0) { $0 + $1.transcriptSegments.count }, await store.keptSegmentsForTesting)
        }
        XCTAssertEqual(snapshot.sessions.map(\.segmentCount), Array(repeating: 3000, count: 90))
        var now = await held()
        XCTAssertEqual(now.list, 0)
        XCTAssertEqual(now.store, 0)
        for id in ids.prefix(3) {
            snapshot.open(id)
            await self.wait { self.held(snapshot) == [id] }
        }
        await snapshot.refresh()
        _ = try await store.loadHistoryForMaintenance()
        now = await held()
        XCTAssertEqual(now.list, 3000)
        XCTAssertEqual(now.store, 3000, "The store has the meeting read last")
        snapshot.open(nil)
        now = await held()
        XCTAssertEqual(now.list, 0)
    }

    // MARK: - Opening

    private func snapshot(_ meetings: [MeetingSession], _ reads: Reads) async -> MeetingHistorySnapshot {
        let snapshot = MeetingHistorySnapshot(load: { meetings.map(\.listed) }, read: { try await reads.read($0) })
        await snapshot.refresh()
        return snapshot
    }

    func testAFastSwitchShowsOnlyTheMeetingThatIsOpen() async throws {
        let first = self.meeting("First", texts: ["a"]), second = self.meeting("Second", texts: ["b"], minutesAgo: 20)
        let third = self.meeting("Third", texts: ["c"], minutesAgo: 30), reads = Reads()
        let snapshot = await self.snapshot([first, second, third], reads)
        snapshot.open(first.id)
        await self.wait { await reads.asked == [first.id] }
        snapshot.open(second.id)
        snapshot.open(third.id)
        await reads.finish(first.id, with: .success(first))
        await self.wait { await reads.asked.count == 2 }
        let asked = await reads.asked
        XCTAssertEqual(asked, [first.id, third.id], "The one passed over is not read")
        XCTAssertEqual(self.held(snapshot), [])
        // The page asks again on every update.
        snapshot.open(third.id)
        await reads.finish(third.id, with: .success(third))
        await self.wait { self.held(snapshot) == [third.id] }
        XCTAssertNil(snapshot.unreadableID)
    }

    func testAMeetingThatCannotBeReadIsAskedForAgain() async {
        let meeting = self.meeting(), reads = Reads()
        let snapshot = await self.snapshot([meeting], reads)
        for result in [Result<MeetingSession?, any Error>.failure(Refused()), .success(nil)] {
            snapshot.readOpenedAgain()
            snapshot.open(meeting.id)
            await self.wait { await !reads.asked.isEmpty }
            await reads.finish(meeting.id, with: result)
            await self.wait { snapshot.unreadableID == meeting.id }
            XCTAssertTrue(self.shown(meeting, in: snapshot)?.needsTranscript == true)
            snapshot.open(nil)
            XCTAssertNil(snapshot.unreadableID)
        }
        snapshot.open(meeting.id)
        await self.wait { await reads.asked.count == 3 }
        await reads.finish(meeting.id, with: .failure(Refused()))
        await self.wait { snapshot.unreadableID == meeting.id }
        snapshot.readOpenedAgain()
        XCTAssertNil(snapshot.unreadableID, "It is being read")
        await self.wait { await reads.asked.count == 4 }
        await reads.finish(meeting.id, with: .success(meeting))
        await self.wait { self.held(snapshot) == [meeting.id] }
    }

    func testALockedRowStaysInTheListWithoutReadingItsWords() async throws {
        var hidden = self.meeting()
        hidden.requiresEncryptedPersistence = true
        hidden.profileOwnership = nil
        let row = hidden.listed
        XCTAssertTrue(row.isLocalContentConcealed)
        let snapshot = MeetingHistorySnapshot(keepsConcealed: true, load: { [row] }, read: { _ in
            XCTFail("A locked recording must not request a transcript")
            return nil
        })
        await snapshot.refresh()
        snapshot.open(row.id)
        await snapshot.refresh()
        XCTAssertEqual(snapshot.sessions, [row])
        XCTAssertTrue(MeetingListSearch.transcriptMatches("two", in: snapshot.sessions).isEmpty)
        do {
            _ = try await snapshot.withTranscript(row)
            XCTFail("There is nothing to share")
        } catch { XCTAssertEqual(error as? MeetingDomainError, .transcriptNotLoaded) }
    }

    func testAChangedRowNeverReusesAnOlderOrUnavailableTranscript() async {
        let old = self.meeting(), reads = Reads()
        var revision = old
        revision.updatedAt = old.updatedAt.addingTimeInterval(5)
        revision.transcriptSegments[0].text = "revised"
        let row = revision.listed
        let snapshot = MeetingHistorySnapshot(keepsConcealed: true, load: { [row] }, read: { try await reads.read($0) })
        snapshot.open(old.id)
        snapshot.applyCommitted(old)
        let refresh = Task { await snapshot.refresh() }
        await self.wait { await reads.asked.count == 1 }
        await reads.finish(row.id, with: .failure(Refused()))
        await refresh.value
        await self.wait { await reads.asked.count == 2 }
        XCTAssertEqual(snapshot.sessions, [row])
        await reads.finish(row.id, with: .success(old))
        await self.wait { snapshot.unreadableID == row.id }
        XCTAssertEqual(self.held(snapshot), [])
        snapshot.readOpenedAgain()
        await self.wait { await reads.asked.count == 3 }
        await reads.finish(row.id, with: .success(revision))
        await self.wait { snapshot.sessions == [revision] }
    }

    func testOpeningAPreviewRetriesWhenTheFullHistoryReplacesIt() async {
        let first = self.meeting("Preview")
        var changed = first
        changed.title = "Newer"
        changed.updatedAt.addTimeInterval(1)
        changed.transcriptSegments[0].text = "changed"
        let current = changed
        let reads = Reads()
        let gate = AsyncStream.makeStream(of: Void.self)
        let snapshot = MeetingHistorySnapshot(
            load: {
                for await _ in gate.stream {}
                return [current.listed]
            },
            read: { try await reads.read($0) },
            recent: { [first.listed] }
        )
        let task = Task { await snapshot.refresh() }
        await self.wait { snapshot.sessions == [first.listed] }
        snapshot.open(first.id)
        await self.wait { await reads.asked.count == 1 }
        gate.continuation.finish()
        await task.value
        XCTAssertEqual(snapshot.sessions, [current.listed])
        await reads.finish(first.id, with: .success(first))
        await self.wait { await reads.asked.count == 2 }
        await reads.finish(first.id, with: .success(current))
        await self.wait { snapshot.sessions == [current] }
        snapshot.open(nil)
        XCTAssertEqual(snapshot.sessions, [current.listed])
        XCTAssertNil(snapshot.unreadableID)
    }

    func testDeletingAnOpenPreviewIgnoresLateReadsEvenIfTheCatalogFails() async {
        let first = self.meeting("Preview")
        let reads = Reads()
        let gate = AsyncStream.makeStream(of: Void.self)
        var loads = 0
        let snapshot = MeetingHistorySnapshot(
            load: { @MainActor in
                loads += 1
                if loads == 1 {
                    for await _ in gate.stream {}
                    return [first.listed]
                }
                throw Refused()
            },
            read: { try await reads.read($0) },
            recent: { @MainActor in loads == 0 ? [first.listed] : [] }
        )
        let task = Task { await snapshot.refresh() }
        await self.wait { loads == 1 && snapshot.sessions == [first.listed] }
        snapshot.open(first.id)
        await self.wait { await reads.asked.count == 1 }
        var foreign = first
        foreign.profileOwnership = .init(profileID: "other", issuer: nil, subject: nil, internalUserID: nil, organizationID: nil, workspaceID: nil)
        snapshot.didDelete(foreign)
        XCTAssertEqual(snapshot.sessions, [first.listed])
        snapshot.didDelete(first)
        XCTAssertTrue(snapshot.sessions.isEmpty)
        await reads.finish(first.id, with: .success(first))
        gate.continuation.finish()
        await task.value
        XCTAssertTrue(snapshot.sessions.isEmpty)
        XCTAssertEqual(loads, 2)
        XCTAssertNotNil(snapshot.errorMessage)
        XCTAssertNil(snapshot.unreadableID)
    }

    func testASaveDuringTheReadIsNotReplacedByTheOlderMeeting() async {
        let meeting = self.meeting(), reads = Reads()
        let snapshot = await self.snapshot([meeting], reads)
        snapshot.open(meeting.id)
        await self.wait { await reads.asked.count == 1 }
        var retried = meeting
        retried.transcriptSegments[0].text = "retried"
        retried.updatedAt = meeting.updatedAt.addingTimeInterval(5)
        snapshot.applyCommitted(retried)
        XCTAssertEqual(self.words(self.shown(meeting, in: snapshot)), ["retried", "two", "three"], "At once")
        await reads.finish(meeting.id, with: .success(meeting))
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(self.words(self.shown(meeting, in: snapshot)), ["retried", "two", "three"])
    }

    func testAFinishedRecordingIsWholeOnItsPageAndLightInTheList() async {
        let open = self.meeting("Open"), other = self.meeting("Other", minutesAgo: 1), reads = Reads()
        let snapshot = await self.snapshot([], reads)
        snapshot.open(open.id)
        snapshot.applyCommitted(open)
        snapshot.applyCommitted(other)
        XCTAssertEqual(self.held(snapshot), [open.id])
        XCTAssertEqual(snapshot.sessions.map(\.segmentCount), [3, 3])
        let asked = await reads.asked
        XCTAssertEqual(asked, [], "Nothing had to be read")

        // The page takes the result from its recording while the list still has to read it.
        let listed = [open.listed]
        XCTAssertEqual(MeetingTranscriptionView.summarySessionSelection(active: nil, selectedID: open.id, history: listed, resumed: open), open)
        XCTAssertEqual(MeetingTranscriptionView.summarySessionSelection(active: open, selectedID: open.id, history: listed, resumed: nil), open)
        var newer = open
        newer.updatedAt = open.updatedAt.addingTimeInterval(1)
        XCTAssertEqual(MeetingTranscriptionView.summarySessionSelection(active: open, selectedID: open.id, history: [newer.listed], resumed: nil),
                       newer.listed, "An older result is not shown for a newer meeting")
        XCTAssertEqual(MeetingTranscriptionView.summarySessionSelection(active: other, selectedID: open.id, history: listed, resumed: other), open.listed)
    }

    func testARefreshReadsAnOpenMeetingThatChangedOnTheDiskBeforeItIsShown() async throws {
        let store = MeetingSessionStore(rootDirectory: self.directory)
        var meeting = self.meeting()
        try await store.create(meeting)
        let snapshot = MeetingHistorySnapshot(store: store)
        await snapshot.refresh()
        snapshot.open(meeting.id)
        await self.wait { self.held(snapshot) == [meeting.id] }
        meeting.transcriptSegments[1].text = "changed"
        meeting.updatedAt = meeting.updatedAt.addingTimeInterval(5)
        try await store.save(meeting)
        var seen: Set<[String]> = []
        let observer = snapshot.objectWillChange.sink { _ in seen.insert(self.words(self.shown(meeting, in: snapshot)) ?? []) }
        defer { observer.cancel() }
        await snapshot.refresh()
        XCTAssertEqual(self.words(self.shown(meeting, in: snapshot)), ["one", "changed", "three"])
        XCTAssertFalse(seen.contains([]), "The page never lost its words")
    }

    // MARK: - Corrections

    func testACorrectionAndItsUndoSurviveLeavingThePage() async throws {
        let store = MeetingSessionStore(rootDirectory: self.directory)
        let meeting = self.meeting()
        try await store.create(meeting)
        let snapshot = MeetingHistorySnapshot(store: store)
        await snapshot.refresh()
        let row = try XCTUnwrap(self.shown(meeting, in: snapshot))
        let word = meeting.transcriptSegments[0]
        let change: (inout MeetingSession) throws -> Void = {
            _ = try $0.apply([.init(segmentID: word.id, text: "1", expectedRevision: word.revision)], shownUnder: nil)
        }
        XCTAssertThrowsError(try snapshot.showEdit(of: row, change), "Nobody corrects words that are not there")
        XCTAssertFalse(snapshot.isSavingEdits)

        snapshot.open(meeting.id)
        await self.wait { self.held(snapshot) == [meeting.id] }
        let edit = try XCTUnwrap(try snapshot.showEdit(of: try XCTUnwrap(self.shown(meeting, in: snapshot)), change))
        XCTAssertEqual(self.words(self.shown(meeting, in: snapshot)), ["1", "two", "three"], "At once")
        let (opened, open) = AsyncStream.makeStream(of: Void.self), (begun, begin) = AsyncStream.makeStream(of: Void.self)
        var stored = meeting
        let save = Task {
            try await snapshot.saveEdit(edit) {
                begin.finish()
                for await _ in opened {}
                try change(&stored)
                try await store.save(stored)
                return stored
            }
        }
        for await _ in begun {}
        snapshot.open(nil)
        XCTAssertEqual(self.words(self.shown(meeting, in: snapshot)), ["1", "two", "three"], "Its save still needs the transcript")
        let undo = try XCTUnwrap(snapshot.showUndo(in: try XCTUnwrap(self.shown(meeting, in: snapshot)), ofSaved: { _ in }))
        XCTAssertEqual(self.words(self.shown(meeting, in: snapshot)), ["one", "two", "three"], "Taken back at once")
        let undone = Task {
            try await snapshot.saveEdit(undo) {
                stored.transcriptSegments = meeting.transcriptSegments
                try await store.save(stored)
                return stored
            }
        }
        open.finish()
        try await save.value
        try await undone.value
        XCTAssertEqual(self.held(snapshot), [], "Let go after the last save")
        let final = try await store.loadTranscript(id: meeting.id)
        XCTAssertEqual(self.words(final), ["one", "two", "three"])
    }

    // MARK: - Profiles

    func testAReadUnderWayIsDroppedWithItsProfile() async throws {
        let meeting = self.meeting(), reads = Reads()
        let snapshot = await self.snapshot([meeting], reads)
        snapshot.open(meeting.id)
        await self.wait { await reads.asked.count == 1 }
        let transition = Task { try await snapshot.prepareForPrivateProfileTransition() }
        await Task.yield()
        await reads.finish(meeting.id, with: .success(meeting))
        try await transition.value
        XCTAssertEqual(snapshot.sessions, [])
        XCTAssertNil(snapshot.unreadableID)
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(snapshot.sessions, [], "Nothing comes back later")

        // With a transcript already there.
        await snapshot.refresh()
        snapshot.applyCommitted(meeting)
        snapshot.open(meeting.id)
        snapshot.applyCommitted(meeting)
        XCTAssertEqual(self.held(snapshot), [meeting.id])
        try await snapshot.prepareForPrivateProfileTransition()
        XCTAssertEqual(snapshot.sessions, [])
    }

    func testAnotherProfilesMeetingIsNotExported() async {
        let meeting = self.meeting(), snapshotReads = Reads()
        let snapshot = await self.snapshot([meeting], snapshotReads)
        var foreign = meeting
        foreign.profileOwnership = .init(profileID: "another", issuer: "https://issuer.invalid", subject: "subject", internalUserID: "user",
                                         organizationID: nil, workspaceID: nil)
        let export = Task { try await snapshot.withTranscript(meeting.listed) }
        await self.wait { await snapshotReads.asked.count == 1 }
        await snapshotReads.finish(meeting.id, with: .success(foreign))
        do {
            _ = try await export.value
            XCTFail("It belongs to somebody else")
        } catch { XCTAssertEqual(error as? MeetingDomainError, .transcriptNotLoaded) }
    }

    /// A list without a separate read, as on iPhone and iPad, keeps whole meetings.
    func testASnapshotWithoutAReadKeepsWholeMeetings() async {
        let meeting = self.meeting()
        let snapshot = MeetingHistorySnapshot(load: { [meeting] })
        await snapshot.refresh()
        snapshot.open(meeting.id)
        snapshot.open(nil)
        snapshot.applyCommitted(meeting)
        XCTAssertEqual(self.held(snapshot), [meeting.id])
    }
}
