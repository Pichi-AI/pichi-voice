@testable import FluidVoice_Debug
import Foundation
import XCTest

/// A title is on screen from the key that confirmed it. Saving a meeting reads and writes all of it, and until
/// that ends no list and no page may show the old title again.
@MainActor
final class MeetingTypedTitleTests: XCTestCase {
    func testPastedTitleKeepsNamesOnOneLineAndPreservesTheRestOfTheText() {
        XCTAssertEqual(EditableTitleDraft.singleLine("Встреча\r\n№1\nЁлка\u{2028}🎙️"), "Встреча №1 Ёлка 🎙️")
        XCTAssertEqual(EditableTitleDraft.singleLine("Plan   #2 - 会议"), "Plan   #2 - 会议")
        XCTAssertEqual(EditableTitleDraft.singleLine("Тема\tкоманды"), "Тема команды")
        XCTAssertEqual(EditableTitleDraft.singleLine("\r\n"), " ")
        XCTAssertEqual(EditableTitleDraft.singleLine(""), "")
    }

    func testClickAwayOnlySubmitsANonemptyChangeToHistory() async throws {
        let meeting = self.session("Old")
        let snapshot = await self.loaded([meeting])
        XCTAssertNil(EditableTitleDraft.changedTitle("  ", original: meeting.title))
        XCTAssertNil(EditableTitleDraft.changedTitle(" Old ", original: meeting.title))
        let value = try XCTUnwrap(EditableTitleDraft.changedTitle("  Ёлка  ", original: meeting.title))
        let change = try XCTUnwrap(snapshot.showTitle(value, for: meeting.id))
        try await snapshot.saveTitle(change) { self.renamed(meeting, value) }
        XCTAssertEqual(snapshot.sessions.first?.displayTitle, "Ёлка")
        XCTAssertFalse(snapshot.isRenaming)
    }

    private struct Refused: Error {}

    private func loaded(_ sessions: [MeetingSession]) async -> MeetingHistorySnapshot {
        let snapshot = MeetingHistorySnapshot(load: { sessions })
        await snapshot.refresh()
        return snapshot
    }

    private func session(_ title: String) -> MeetingSession { PichiMeetingUIFixtures.session(title, state: .completed) }

    private func renamed(_ session: MeetingSession, _ title: String) -> MeetingSession {
        var session = session
        session.title = title
        return session
    }

    func testTheTypedTitleShowsBeforeTheSaveStartsAndSurvivesAReloadOfTheOldOne() async throws {
        let meeting = self.session("Old"), other = self.session("Other")
        let snapshot = await self.loaded([meeting, other])
        let typed = try XCTUnwrap(snapshot.showTitle("  New  ", for: meeting.id))
        // Nothing was awaited since the title was confirmed.
        XCTAssertEqual(snapshot.sessions.map(\.displayTitle), ["New", "Other"])
        XCTAssertEqual(snapshot.titled(meeting).displayTitle, "New", "The recorder's own copy shows it too")
        XCTAssertTrue(snapshot.isRenaming)

        try await snapshot.saveTitle(typed) {
            await snapshot.refresh()
            XCTAssertEqual(snapshot.sessions.map(\.displayTitle), ["New", "Other"], "The disk still has the old title")
            return self.renamed(meeting, "New")
        }
        XCTAssertFalse(snapshot.isRenaming)
        XCTAssertEqual(snapshot.sessions.map(\.displayTitle), ["New", "Other"])
    }

    func testAFailedSaveBringsTheSavedTitleBack() async throws {
        let meeting = self.session("Old")
        let snapshot = await self.loaded([meeting])
        let typed = try XCTUnwrap(snapshot.showTitle("New", for: meeting.id))
        do {
            try await snapshot.saveTitle(typed) { throw Refused() }
            XCTFail("The failure must reach the page, which reports it")
        } catch is Refused {}
        XCTAssertEqual(snapshot.sessions.map(\.displayTitle), ["Old"])
        XCTAssertFalse(snapshot.isRenaming)
        XCTAssertNil(snapshot.showTitle(" \n", for: meeting.id), "A title without text changes nothing")
    }

    func testRenamesAreSavedOneAfterAnotherAndOnlyTheLastTitleOfAMeetingIsSaved() async throws {
        let first = self.session("First"), second = self.session("Second")
        let snapshot = await self.loaded([first, second])
        let gate = Gate()
        var saves: [String] = []
        func rename(_ meeting: MeetingSession, _ title: String) throws -> Task<Void, Error> {
            let typed = try XCTUnwrap(snapshot.showTitle(title, for: meeting.id))
            return Task {
                try await snapshot.saveTitle(typed) {
                    saves.append(title)
                    if title == "A" { await gate.wait() }
                    return self.renamed(meeting, title)
                }
            }
        }
        let a = try rename(first, "A")
        await gate.reached()
        let b = try rename(first, "B"), c = try rename(second, "C")
        for _ in 0..<20 { await Task.yield() }
        let d = try rename(first, "D")
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(saves, ["A"], "The next save waits for the one before it")
        XCTAssertEqual(snapshot.sessions.map(\.displayTitle), ["D", "C"])

        await gate.open()
        for task in [a, b, c, d] { try await task.value }
        XCTAssertEqual(saves, ["A", "C", "D"], "B was typed over before its turn")
        XCTAssertEqual(snapshot.sessions.map(\.displayTitle), ["D", "C"])
        XCTAssertFalse(snapshot.isRenaming)
    }

    func testQuittingWaitsForAcceptedTitlesButNotWithoutEnd() async throws {
        let first = self.session("First"), second = self.session("Second")
        let snapshot = await self.loaded([first, second])
        let gate = Gate()
        var saved: [String] = []
        let saves = try [(first, "A"), (second, "B")].map { meeting, title in
            let typed = try XCTUnwrap(snapshot.showTitle(title, for: meeting.id))
            return Task {
                try await snapshot.saveTitle(typed) {
                    if title == "A" { await gate.wait() }
                    saved.append(title)
                    return self.renamed(meeting, title)
                }
            }
        }
        await gate.reached()
        await MeetingHistorySnapshot.finishSavingEdits(within: .milliseconds(60))
        XCTAssertEqual(saved, [], "A save that does not end holds the app only for a while")

        let quit = Task { await MeetingHistorySnapshot.finishSavingEdits(); return saved }
        for _ in 0..<20 { await Task.yield() }
        await gate.open()
        let savedBeforeQuitting = await quit.value
        XCTAssertEqual(savedBeforeQuitting, ["A", "B"], "The title waiting for its turn is saved too")
        for save in saves { try await save.value }
        let start = ContinuousClock.now
        await MeetingHistorySnapshot.finishSavingEdits()
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(1), "Nothing to wait for")
    }

    func testEveryPageOfAMeetingShowsTheTypedTitle() async throws {
        let meeting = self.session("Old")
        let snapshot = await self.loaded([meeting])
        _ = snapshot.showTitle("New", for: meeting.id)
        let live = MeetingLiveTranscriptSnapshot.empty
        let screens: [MeetingTranscriptionCanvasState] = [
            .setup(isStarting: false, recentSession: meeting), .recording(session: meeting, trackHealth: [:], liveTranscript: live),
            .stopping(session: meeting, trackHealth: [:], liveTranscript: live), .processing(session: meeting, stage: .pending),
            .result(meeting), .failed(session: meeting, message: "")
        ]
        for screen in screens {
            let shown: MeetingSession? = switch screen.showing(snapshot.titled) {
            case let .setup(_, session), let .failed(session, _): session
            case let .recording(session, _, _), let .stopping(session, _, _), let .processing(session, _), let .result(session): session
            }
            XCTAssertEqual(shown?.displayTitle, "New", "\(screen)")
        }
    }
}

/// Holds a save until the test opens it.
private actor Gate {
    private var waiter: CheckedContinuation<Void, Never>?

    func wait() async { await withCheckedContinuation { self.waiter = $0 } }
    func reached() async { while self.waiter == nil { await Task.yield() } }
    func open() { self.waiter?.resume(); self.waiter = nil }
}
