import AppKit
@testable import FluidVoice_Debug
import SwiftUI
import XCTest

final class MeetingListSearchTests: XCTestCase {
    private func session(title: String = "Synthetic meeting", said: [String]) -> MeetingSession {
        let microphone = MeetingMicrophoneIdentity(captureDeviceID: "fixture", displayName: "Mic")
        var session = MeetingSession(
            configuration: .init(mode: .inRoom, title: title, languageCode: "ru", microphone: microphone),
            timebase: .init(
                startedHostTime: 1,
                machTimebaseNumerator: 1,
                machTimebaseDenominator: 1,
                firstPresentationTime: .init(value: 0, timescale: 1000)
            )
        )
        let trackID = UUID()
        session.transcriptSegments = said.enumerated().map { index, text in
            MeetingTranscriptSegment(
                id: UUID(),
                start: .init(value: Int64(index * 1000), timescale: 1000),
                end: .init(value: Int64(index * 1000 + 900), timescale: 1000),
                sourceTrackID: trackID,
                speakerID: nil,
                text: text,
                revision: 0,
                status: .final,
                overlap: .none,
                completeness: .complete
            )
        }
        return session
    }

    func testFindsWhatWasSaidAsWellAsTheTitle() {
        let said = self.session(said: ["Обсудили бюджет на квартал."])
        let titled = self.session(title: "Бюджет", said: ["Другая тема."])
        let other = self.session(said: ["Ничего похожего."])
        let all = [said, titled, other]

        let ids = MeetingListSearch.transcriptMatches("  БЮДЖЕТ ", in: all)
        XCTAssertEqual(ids, [said.id])
        let found = MeetingListSearch.Found(query: "БЮДЖЕТ", sessionIDs: ids, revisions: all.map(MeetingListSearch.Revision.init))
        XCTAssertEqual(MeetingListSearch.matching(all, query: "бюджет", found: found).map(\.id), [said.id, titled.id])
        XCTAssertEqual(MeetingListSearch.matching(all, query: " ", found: .init()).count, 3)
        XCTAssertTrue(MeetingListSearch.transcriptMatches("", in: all).isEmpty)
    }

    func testAListPassKeepsOrderRevisionsAndTheLockedRowBoundary() {
        let said = self.session(said: ["Проект Ёж"])
        let titled = self.session(title: "Проект", said: [])
        var locked = self.session(title: "Проект", said: ["Проект"])
        locked.profileOwnership = .init(profileID: "other", issuer: nil, subject: nil, internalUserID: nil, organizationID: nil, workspaceID: nil)
        locked.requiresEncryptedPersistence = true
        let all = [said, locked, titled]
        let prior = MeetingListSearch.Found(query: "Про", sessionIDs: [said.id, locked.id], revisions: all.map(MeetingListSearch.Revision.init))
        XCTAssertEqual(MeetingListSearch.matching(all, query: "", found: prior), [said, titled])
        var asked: [UUID] = []
        let visible = MeetingListSearch.matching(all, query: "", found: prior) { row in
            asked.append(row.id)
            return true
        }
        XCTAssertEqual(visible, all)
        XCTAssertEqual(asked, [locked.id])
        for text in [" ", "  проект   "] {
            let rows = MeetingListSearch.matching(all, query: text, found: prior) { _ in
                XCTFail("A search must not request the contents of a locked meeting")
                return true
            }
            XCTAssertEqual(rows, [said, titled])
        }
        var renamed = said
        renamed.updatedAt.addTimeInterval(1)
        XCTAssertEqual(MeetingListSearch.matching([renamed, titled], query: "проект", found: prior), [titled])
        XCTAssertTrue(MeetingListSearch.matching(all, query: "совсем другое", found: prior).isEmpty)
        XCTAssertEqual(MeetingListSearch.matching([titled, said], query: "  ", found: prior), [titled, said])
    }

    func testFindsTheMeetingByItsNotes() {
        var noted = self.session(said: ["Другая тема."])
        noted.notes = "- Позвонить подрядчику"
        let silent = self.session(said: [])
        XCTAssertEqual(MeetingListSearch.transcriptMatches("ПОДРЯДЧИК", in: [noted, silent]), [noted.id])
    }

    func testMatchesForReplacedWordsAreNotShownWhileTheNewOnesAreSearched() {
        let said = self.session(said: ["Обсудили бюджет на квартал."])
        let found = MeetingListSearch.Found(query: "бюджет", sessionIDs: [said.id], revisions: [.init(said)])
        XCTAssertEqual(MeetingListSearch.matching([said], query: "бюджет на", found: found), [said], "Still typing")
        XCTAssertEqual(MeetingListSearch.matching([said], query: "бюдж", found: found), [said], "Erasing")
        XCTAssertTrue(MeetingListSearch.matching([said], query: "отпуск", found: found).isEmpty)
    }

    func testAnOlderMatchCannotMoveToAnotherOwnerOrEditedRecording() {
        let said = self.session(said: ["План на неделю"])
        let found = MeetingListSearch.Found(query: "план", sessionIDs: [said.id], revisions: [.init(said)])
        var edited = said
        edited.updatedAt.addTimeInterval(1)
        edited.transcriptSegments[0].text = "Прогноз"
        var other = edited
        other.updatedAt = said.updatedAt
        other.profileOwnership = .init(profileID: "other", issuer: nil, subject: nil, internalUserID: nil, organizationID: nil, workspaceID: nil)
        for session in [edited, other] {
            XCTAssertTrue(found.isSearching("план", in: [session]))
            XCTAssertTrue(MeetingListSearch.matching([session], query: "план", found: found).isEmpty)
        }
    }

    func testEchoEarlierTextAndConcealedMeetingsAreNotSearched() {
        var hidden = self.session(said: ["Public words", "Speaker echo of a secret"])
        hidden.transcriptSegments[0].originalText = "Secret wording before redaction"
        hidden.transcriptSegments[1].isLikelyEcho = true
        var concealed = self.session(said: ["secret"])
        concealed.notes = "secret"
        concealed.requiresEncryptedPersistence = true
        concealed.profileOwnership = .init(
            profileID: "fixture-account",
            issuer: "https://issuer.invalid",
            subject: "subject",
            internalUserID: "user",
            organizationID: nil,
            workspaceID: nil
        )
        XCTAssertTrue(concealed.isLocalContentConcealed)
        XCTAssertTrue(MeetingListSearch.transcriptMatches("secret", in: [hidden, concealed]).isEmpty)
    }

    func testOnlyAFullTranscriptDelaysTheMacListSearch() {
        let meeting = self.session(said: ["A spoken word"])
        XCTAssertFalse(MeetingListSearch.shouldDebounce([meeting.listed, self.session(said: [])]))
        XCTAssertTrue(MeetingListSearch.shouldDebounce([meeting.listed, meeting]))
    }

    /// The modifier both lists use: it fills the matches off the main actor and clears them.
    @MainActor
    func testTheListModifierPublishesMatchesForTheTypedWords() async throws {
        let said = self.session(said: ["Обсудили бюджет на квартал."])
        let model = SearchModel(sessions: [said, self.session(said: ["Другое."])])
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: SearchHost(model: model))
        window.orderBack(nil)
        defer { window.close() }

        model.query = "бюджет"
        try await self.wait { model.found.sessionIDs == [said.id] && !model.found.isSearching(model.query, in: model.sessions) }
        let later = self.session(said: ["Бюджет"])
        model.sessions.append(later)
        XCTAssertTrue(model.found.isSearching(model.query, in: model.sessions))
        try await self.wait { model.found.sessionIDs == [said.id, later.id] && !model.found.isSearching(model.query, in: model.sessions) }
        model.sessions[1].updatedAt.addTimeInterval(1)
        model.sessions[1].notes = "бюджет"
        XCTAssertTrue(model.found.isSearching(model.query, in: model.sessions))
        try await self.wait { model.found.sessionIDs.count == 3 && !model.found.isSearching(model.query, in: model.sessions) }
        XCTAssertFalse(model.found.isSearching("  ", in: model.sessions))
        // Hold real matches before the modifier publishes them. Only replacing its input can cancel that task.
        defer { model.release?.resume() }
        model.query = "бю"
        try await self.wait { model.release != nil }
        XCTAssertEqual(model.heldMatches.count, 3)
        model.sessions = model.sessions.map(\.listed)
        model.query = "другое"
        try await self.wait {
            model.found.sessionIDs == [model.sessions[1].id] && !model.found.isSearching(model.query, in: model.sessions)
        }
        let current = model.found
        model.release?.resume()
        model.release = nil
        try await self.wait { model.finishedCancelled != nil }
        XCTAssertEqual(model.finishedCancelled, true)
        XCTAssertEqual(model.found, current)
        model.query = ""
        try await self.wait { model.found == .init() }
    }

    @MainActor
    private func wait(until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(condition())
    }
}

@MainActor private final class SearchModel: ObservableObject {
    @Published var query = ""
    @Published var found = MeetingListSearch.Found()
    @Published var sessions: [MeetingSession]

    var release: CheckedContinuation<Void, Never>?
    var heldMatches = Set<UUID>()
    var finishedCancelled: Bool?

    func scan(_ query: String, in sessions: [MeetingSession]) async -> Set<UUID> {
        let matches = await MeetingListSearch.scan(query, in: sessions)
        if query == "бю" {
            self.heldMatches = matches
            await withCheckedContinuation { self.release = $0 }
            self.finishedCancelled = Task.isCancelled
        }
        return matches
    }

    init(sessions: [MeetingSession]) {
        self.sessions = sessions
    }
}

private struct SearchHost: View {
    @ObservedObject var model: SearchModel

    var body: some View {
        Color.clear.meetingTranscriptSearch(self.model.query, in: self.model.sessions, found: self.$model.found, scan: self.model.scan)
    }
}
