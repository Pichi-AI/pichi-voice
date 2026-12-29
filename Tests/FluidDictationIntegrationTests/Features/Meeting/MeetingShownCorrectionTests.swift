import Combine
@testable import FluidVoice_Debug
import Foundation
import XCTest

/// A corrected word or name is on screen from the key that confirmed it, like a title. Until its save ends, no list and
/// no page may show the old one again, and the next correction does not wait.
@MainActor
final class MeetingShownCorrectionTests: XCTestCase {
    private struct Refused: Error {}

    private func meeting() -> MeetingSession {
        PichiMeetingUIFixtures.withTranscript(PichiMeetingUIFixtures.withFinalizedAudio(PichiMeetingUIFixtures.session("Review", state: .completed)),
                                              texts: ["one", "two", "three"])
    }

    private func loaded(_ sessions: [MeetingSession]) async -> MeetingHistorySnapshot {
        let snapshot = MeetingHistorySnapshot(load: { sessions })
        await snapshot.refresh()
        return snapshot
    }

    private func words(of id: MeetingSessionID, in snapshot: MeetingHistorySnapshot) -> [String] {
        snapshot.sessions.first { $0.id == id }?.transcriptSegments.map(\.text) ?? []
    }

    private func correction(of index: Int, in session: MeetingSession, to text: String) -> (inout MeetingSession) throws -> Void {
        let word = session.transcriptSegments[index]
        return { _ = try $0.apply([.init(segmentID: word.id, text: text, expectedRevision: word.revision)], shownUnder: nil) }
    }

    func testCorrectionsShowAtOnceAndAreStoredInTheirOrder() async throws {
        let meeting = self.meeting(), other = PichiMeetingUIFixtures.session("Other", state: .completed)
        let snapshot = await self.loaded([meeting, other])
        let (opened, open) = AsyncStream.makeStream(of: Void.self)
        var stored = meeting, saves: [String] = []
        func correct(_ index: Int, to text: String) throws -> Task<Void, Error> {
            // The page passes the meeting as it shows it, with the corrections before this one.
            let shown = try XCTUnwrap(snapshot.sessions.first { $0.id == meeting.id })
            let change = self.correction(of: index, in: shown, to: text)
            let edit = try XCTUnwrap(try snapshot.showEdit(of: shown, change))
            return Task {
                try await snapshot.saveEdit(edit) {
                    saves.append(text)
                    if text == "1" { for await _ in opened {} }
                    try change(&stored)
                    return stored
                }
            }
        }
        let first = try correct(0, to: "1")
        XCTAssertEqual(self.words(of: meeting.id, in: snapshot), ["1", "two", "three"], "Nothing was awaited since the correction")
        for _ in 0..<20 { await Task.yield() }
        // The same word again, and another one.
        let again = try correct(0, to: "first"), second = try correct(1, to: "second")
        let title = try XCTUnwrap(snapshot.showTitle("Renamed", for: meeting.id))
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(saves, ["1"], "One save at a time")
        XCTAssertEqual(self.words(of: meeting.id, in: snapshot), ["first", "second", "three"])
        XCTAssertEqual(snapshot.sessions.map(\.displayTitle), ["Renamed", "Other"])
        _ = try XCTUnwrap(snapshot.showTitle("Elsewhere", for: other.id))
        XCTAssertEqual([meeting.id, other.id].map(snapshot.isSavingCorrections), [true, false], "A title is nothing to undo")
        snapshot.dropTitle(try XCTUnwrap(snapshot.showTitle("Other", for: other.id)))
        await snapshot.refresh()
        XCTAssertEqual(self.words(of: meeting.id, in: snapshot), ["first", "second", "three"], "The disk still has the old words")

        var shown: Set<[String]> = []
        let observer = snapshot.objectWillChange.sink { _ in shown.insert(self.words(of: meeting.id, in: snapshot)) }
        defer { observer.cancel() }
        open.finish()
        for save in [first, again, second] { try await save.value }
        XCTAssertEqual(saves, ["1", "first", "second"], "Every correction is stored, unlike a title that was typed over")
        XCTAssertEqual(shown, [["first", "second", "three"]], "No old word came back between the saves")
        XCTAssertTrue(snapshot.isSavingEdits, "The title waits for its own save")
        snapshot.dropTitle(title)
        XCTAssertFalse(snapshot.isSavingEdits)
        XCTAssertEqual(self.words(of: meeting.id, in: snapshot), stored.transcriptSegments.map(\.text))
    }

    func testOnlyTheCorrectionThatCouldNotBeStoredIsTakenBack() async throws {
        let meeting = self.meeting()
        let snapshot = await self.loaded([meeting])
        let changes = [self.correction(of: 0, in: meeting, to: "1"), self.correction(of: 1, in: meeting, to: "2")]
        let edits = try changes.map { try XCTUnwrap(try snapshot.showEdit(of: snapshot.sessions[0], $0)) }
        XCTAssertEqual(self.words(of: meeting.id, in: snapshot), ["1", "2", "three"])
        do {
            try await snapshot.saveEdit(edits[0]) { throw Refused() }
            XCTFail("The page has to hear of it")
        } catch is Refused {}
        XCTAssertEqual(self.words(of: meeting.id, in: snapshot), ["one", "2", "three"])
        try await snapshot.saveEdit(edits[1]) {
            var stored = meeting
            try changes[1](&stored)
            return stored
        }
        XCTAssertEqual(self.words(of: meeting.id, in: snapshot), ["one", "2", "three"])
        XCTAssertFalse(snapshot.isSavingEdits)
    }

    func testAWordThatChangedMeanwhileIsRefusedBeforeAnythingIsShown() async throws {
        let meeting = self.meeting()
        let snapshot = await self.loaded([meeting])
        let late = self.correction(of: 0, in: meeting, to: "late")
        _ = try snapshot.showEdit(of: meeting, self.correction(of: 0, in: meeting, to: "1"))
        XCTAssertThrowsError(try snapshot.showEdit(of: snapshot.sessions[0], late)) {
            XCTAssertEqual($0 as? MeetingDomainError, .staleTranscriptEdit)
        }
        XCTAssertEqual(self.words(of: meeting.id, in: snapshot), ["1", "two", "three"])
    }

    /// Sharing and exporting read the meeting from the disk, which has its old title, name and words until the saves end.
    func testAFileMadeDuringASaveCarriesWhatTheScreenShows() async throws {
        let folder = PichiMeetingUIFixtures.temporaryDirectory("shown-corrections")
        defer { try? FileManager.default.removeItem(at: folder) }
        let meeting = self.meeting(), store = MeetingSessionStore(rootDirectory: folder)
        let snapshot = await self.loaded([meeting])
        let missing = try await snapshot.storedSource(of: meeting, in: store)
        XCTAssertNil(missing, "Nothing is stored yet")
        try await store.create(meeting)
        let speaker = try XCTUnwrap(meeting.speakers.first)
        _ = try snapshot.showEdit(of: meeting, self.correction(of: 0, in: meeting, to: "1"))
        _ = try snapshot.showEdit(of: meeting) { try $0.apply(MeetingSpeakerEdits(names: [speaker.id: "Renamed Ada"])) }
        _ = snapshot.showTitle("Renamed review", for: meeting.id)

        let source = try await snapshot.storedSource(of: meeting, in: store)
        let file = try XCTUnwrap(source)
        XCTAssertEqual(file.session.displayTitle, "Renamed review")
        XCTAssertEqual(file.session.transcriptSegments.map(\.text), ["1", "two", "three"])
        XCTAssertEqual(file.session.speakers.first?.displayName, "Renamed Ada")
        let directory = try await store.sessionDirectory(for: meeting.id)
        XCTAssertEqual(file.directory, directory)
        let stored = try await store.load(id: meeting.id)
        XCTAssertEqual(stored?.transcriptSegments.map(\.text), ["one", "two", "three"], "Making a file saves nothing")
    }

    // MARK: - Undo

    /// Saving a whole meeting takes a while. Here it ends when the test says so.
    private final class Disk {
        private(set) var meeting: MeetingSession
        private(set) var saves: [String] = []
        var refuses = false
        private let (opened, open) = AsyncStream.makeStream(of: Void.self)

        init(_ meeting: MeetingSession) { self.meeting = meeting }

        func save(_ name: String, _ change: (inout MeetingSession) throws -> Void) async throws -> MeetingSession {
            self.saves.append(name)
            for await _ in self.opened {}
            if self.refuses { throw Refused() }
            try change(&self.meeting)
            return self.meeting
        }

        func finish() { self.open.finish() }
    }

    /// Corrects a word of the only meeting as its page does: shown at once, saved in its turn.
    private func correct(_ index: Int, to text: String, in snapshot: MeetingHistorySnapshot, on disk: Disk)
        async throws -> (edit: MeetingHistorySnapshot.TypedEdit, save: Task<Void, Error>) {
        let shown = snapshot.sessions[0], change = self.correction(of: index, in: shown, to: text)
        let edit = try XCTUnwrap(try snapshot.showEdit(of: shown, change))
        let save = Task { try await snapshot.saveEdit(edit) { try await disk.save(text, change) } }
        for _ in 0..<20 { await Task.yield() }
        return (edit, save)
    }

    /// Nobody waits for the disk to see an undo. A correction that was not being saved yet is simply given up.
    func testUndoGivesUpACorrectionThatWaitsForItsSave() async throws {
        let meeting = self.meeting(), disk = Disk(meeting)
        let snapshot = await self.loaded([meeting])
        var saves: [Task<Void, Error>] = []
        for (index, text) in ["1", "2", "3"].enumerated() { saves.append(try await self.correct(index, to: text, in: snapshot, on: disk).save) }
        XCTAssertEqual(self.words(of: meeting.id, in: snapshot), ["1", "2", "3"])
        for left in [["1", "2", "three"], ["1", "two", "three"]] {
            XCTAssertNil(snapshot.showUndo(in: snapshot.sessions[0]) { _ in XCTFail("Nothing saved is taken back") }, "Nothing is left to save")
            XCTAssertEqual(self.words(of: meeting.id, in: snapshot), left)
        }
        disk.finish()
        for save in saves { try await save.value }
        XCTAssertEqual(disk.saves, ["1"])
        XCTAssertEqual(self.words(of: meeting.id, in: snapshot), ["1", "two", "three"])
        XCTAssertFalse(snapshot.isSavingEdits)
    }

    /// One that is being saved already is taken back right after that. What it changed does not return for a moment.
    func testUndoOfACorrectionThatIsBeingSavedIsStoredAfterIt() async throws {
        let meeting = self.meeting(), disk = Disk(meeting), speaker = try XCTUnwrap(meeting.speakers.first)
        let snapshot = await self.loaded([meeting])
        let word = self.correction(of: 0, in: meeting, to: "1")
        let change = { (session: inout MeetingSession) in
            try word(&session)
            try session.apply(MeetingSpeakerEdits(names: [speaker.id: "Renamed Ada"]))
        }
        let edit = try XCTUnwrap(try snapshot.showEdit(of: meeting, change))
        let first = Task { try await snapshot.saveEdit(edit) { try await disk.save("1", change) } }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(disk.saves, ["1"])
        XCTAssertEqual(snapshot.sessions[0].speakers.first?.displayName, "Renamed Ada")

        let undone = try XCTUnwrap(snapshot.showUndo(in: snapshot.sessions[0]) { _ in XCTFail("The last saved correction is another one") })
        XCTAssertEqual(snapshot.sessions[0].transcriptSegments, meeting.transcriptSegments)
        XCTAssertEqual(snapshot.sessions[0].speakers, meeting.speakers)
        XCTAssertNil(snapshot.showUndo(in: snapshot.sessions[0]) { _ in XCTFail("One undo at a time") })
        XCTAssertEqual(snapshot.sessions[0].transcriptSegments, meeting.transcriptSegments)
        let undo = Task {
            try await snapshot.saveEdit(undone) {
                try await disk.save("undo") { ($0.transcriptSegments, $0.speakers) = (meeting.transcriptSegments, meeting.speakers) }
            }
        }
        for _ in 0..<20 { await Task.yield() }
        let next = try await self.correct(0, to: "first", in: snapshot, on: disk).save

        var shown: Set<[String]> = []
        let observer = snapshot.objectWillChange.sink { _ in shown.insert(self.words(of: meeting.id, in: snapshot)) }
        defer { observer.cancel() }
        disk.finish()
        for save in [first, undo, next] { try await save.value }
        XCTAssertEqual(disk.saves, ["1", "undo", "first"])
        XCTAssertEqual(shown, [["first", "two", "three"]])
        XCTAssertEqual(snapshot.sessions[0].transcriptSegments, disk.meeting.transcriptSegments)
        XCTAssertEqual(snapshot.sessions[0].speakers, meeting.speakers)
        XCTAssertFalse(snapshot.isSavingEdits)
    }

    /// When that correction is refused in the end, nothing on the disk has to be taken back, and nobody has to hear of it.
    func testUndoOfARefusedCorrectionSavesNothing() async throws {
        let meeting = self.meeting(), disk = Disk(meeting)
        disk.refuses = true
        let snapshot = await self.loaded([meeting])
        let first = try await self.correct(0, to: "1", in: snapshot, on: disk)
        let undone = try XCTUnwrap(snapshot.showUndo(in: snapshot.sessions[0]) { _ in XCTFail("Nothing saved is taken back") })
        let undo = Task { try await snapshot.saveEdit(undone) { try await disk.save("undo") { _ in } } }
        disk.finish()
        do {
            try await first.save.value
            XCTFail("The page hears of it and keeps it to itself")
        } catch is Refused {}
        XCTAssertTrue(first.edit.isUndone)
        try await undo.value
        XCTAssertEqual(disk.saves, ["1"])
        XCTAssertEqual(self.words(of: meeting.id, in: snapshot), ["one", "two", "three"])
        XCTAssertFalse(snapshot.isSavingEdits)
    }

    func testUndoOfASavedCorrectionShowsWhatItKnowsOfIt() async throws {
        let meeting = self.meeting()
        let snapshot = await self.loaded([meeting])
        _ = snapshot.showTitle("Renamed", for: meeting.id)
        let edit = try XCTUnwrap(snapshot.showUndo(in: snapshot.sessions[0]) { $0.transcriptSegments[0].text = "before" }, "A title is nothing to undo")
        XCTAssertEqual(self.words(of: meeting.id, in: snapshot), ["before", "two", "three"])
        XCTAssertNil(snapshot.showUndo(in: snapshot.sessions[0]) { _ in XCTFail("One undo at a time") })
        XCTAssertFalse(edit.isUndone)
        XCTAssertEqual(snapshot.sessions[0].displayTitle, "Renamed")
    }

    func testALockedMeetingShowsNoCorrection() async throws {
        let meeting = self.meeting()
        let snapshot = await self.loaded([meeting])
        _ = try snapshot.showEdit(of: meeting, self.correction(of: 0, in: meeting, to: "1"))
        var locked = meeting
        locked.requiresEncryptedPersistence = true
        locked.profileOwnership = nil
        XCTAssertTrue(locked.isLocalContentConcealed)
        XCTAssertEqual(snapshot.edited(locked), locked)
        XCTAssertEqual(snapshot.edited(meeting).transcriptSegments[0].text, "1")
    }
}
