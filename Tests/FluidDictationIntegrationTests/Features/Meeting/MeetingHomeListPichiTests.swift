@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Pichi's additions to the parent's meeting list: profile-scoped navigation and actions, and the
/// row's display title and saved place.
@MainActor
final class MeetingHomeListPichiTests: XCTestCase {
    private static let accountOwnership = MeetingProfileOwnership(
        profileID: "account-a", issuer: "https://issuer.example", subject: "subject-a",
        internalUserID: nil, organizationID: nil, workspaceID: nil
    )

    private static func session(title: String = "Zoom call", startedAt: Date = Date(timeIntervalSince1970: 1_800_000_000)) -> MeetingSession {
        MeetingSession(
            configuration: MeetingCaptureConfiguration(
                mode: .systemAudio,
                title: title,
                applicationAudioScope: .systemAudio,
                microphone: MeetingMicrophoneIdentity(captureDeviceID: "mic", displayName: "Mic"),
                timestampDefaultTitle: true
            ),
            startedAt: startedAt,
            timebase: MeetingTimebaseMetadata(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil)
        )
    }

    private static func location() -> MeetingLocation {
        MeetingLocation(latitude: 51.5, longitude: -0.1, horizontalAccuracy: 25,
                        capturedAt: Date(timeIntervalSince1970: 1_800_000_000),
                        addresses: ["en": "10 Example Street, Sample City", "ru": "Примерная улица, 10, Тестовый город"])
    }

    private static func loadedSnapshot(_ sessions: [MeetingSession]) async -> MeetingHistorySnapshot {
        let snapshot = MeetingHistorySnapshot { sessions }
        await snapshot.refresh()
        return snapshot
    }

    // MARK: - Profile switch

    func testProfileSwitchClosesTheOpenMeetingAndTheNextVisitReloadsHistory() async throws {
        let session = Self.session()
        let snapshot = await Self.loadedSnapshot([session])
        let projection = MeetingViewPrivateProjection()
        projection.selectedHistorySessionID = session.id
        let visited = Date(timeIntervalSince1970: 1_800_000_100)
        let revisit = visited.addingTimeInterval(5)
        XCTAssertEqual(snapshot.sessions, [session])
        XCTAssertEqual(MeetingTranscriptionView.route(openMeetingID: projection.selectedHistorySessionID, isNewRecording: false), .meeting(session.id))
        XCTAssertEqual(MeetingTranscriptionView.pageRefresh(lastRefresh: visited, historyLoaded: snapshot.hasLoaded, now: revisit), .skip)

        try await projection.prepareForPrivateProfileTransition()
        try await snapshot.prepareForPrivateProfileTransition()

        XCTAssertNil(projection.selectedHistorySessionID)
        XCTAssertEqual(MeetingTranscriptionView.route(openMeetingID: projection.selectedHistorySessionID, isNewRecording: false), .home)
        XCTAssertTrue(snapshot.sessions.isEmpty, "The previous profile's meetings leave the list")
        XCTAssertEqual(
            MeetingTranscriptionView.pageRefresh(lastRefresh: visited, historyLoaded: snapshot.hasLoaded, now: revisit), .full,
            "A recent refresh of the previous profile does not stand in for this profile's history"
        )
    }

    func testPageRefreshFollowsTheParentsThirtySecondCheck() {
        let last = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(MeetingTranscriptionView.pageRefresh(lastRefresh: nil, historyLoaded: true, now: last), .full)
        XCTAssertEqual(MeetingTranscriptionView.pageRefresh(lastRefresh: last, historyLoaded: true, now: last.addingTimeInterval(29)), .skip)
        XCTAssertEqual(MeetingTranscriptionView.pageRefresh(lastRefresh: last, historyLoaded: true, now: last.addingTimeInterval(30)), .afterSettling)
        XCTAssertEqual(MeetingTranscriptionView.pageRefresh(lastRefresh: last, historyLoaded: false, now: last.addingTimeInterval(29)), .full)
    }

    func testAnOpenMeetingWinsOverTheRecordingView() {
        let id = UUID()
        XCTAssertEqual(MeetingTranscriptionView.route(openMeetingID: id, isNewRecording: true), .meeting(id))
        XCTAssertEqual(MeetingTranscriptionView.route(openMeetingID: nil, isNewRecording: true), .newRecording)
        XCTAssertEqual(MeetingTranscriptionView.route(openMeetingID: nil, isNewRecording: false), .home)
    }

    // MARK: - Home actions

    func testHomeActionsCapturedBeforeAProfileSwitchDoNothing() async throws {
        let session = Self.session()
        let projection = MeetingViewPrivateProjection()
        let stamp = try XCTUnwrap(projection.capture(), "The test host admits work for the visible guest profile")
        let log = HomeActionLog()
        let actions = log.actions.admitted { projection.accepts(stamp) }

        Self.invokeAll(actions, session: session)
        XCTAssertEqual(log.calls, HomeActionLog.allActions)

        try await projection.prepareForPrivateProfileTransition()
        Self.invokeAll(actions, session: session)
        XCTAssertEqual(log.calls, HomeActionLog.allActions, "No action from the previous render runs after the switch")

        // The next render captures a new stamp, so the page works again.
        let fresh = try XCTUnwrap(projection.capture())
        log.actions.admitted { projection.accepts(fresh) }.openMeeting(session.id)
        XCTAssertEqual(log.calls.last, "openMeeting")
    }

    func testAdmissionIsCheckedWhenTheActionRuns() {
        let session = Self.session()
        let log = HomeActionLog()
        var admits = true
        let actions = log.actions.admitted { admits }
        admits = false
        Self.invokeAll(actions, session: session)
        XCTAssertTrue(log.calls.isEmpty)
        admits = true
        actions.requestDeletion(session.id)
        XCTAssertEqual(log.calls, ["requestDeletion"])
    }

    func testDeleteAndRenameKeepTheListedSessionsOwnership() async throws {
        var listed = Self.session(title: "Planning")
        listed.profileOwnership = Self.accountOwnership
        let snapshot = await Self.loadedSnapshot([listed])
        let log = ListedSessionLog()
        let delete = MeetingHomeActions.forListedSession(in: { snapshot.sessions }) { log.deleted.append($0) }
        let rename = MeetingHomeActions.renamingListedSession(in: { snapshot.sessions }) { log.renamed.append(($0, $1)) }

        delete(listed.id)
        rename(listed.id, "Renamed")
        XCTAssertEqual(log.deleted, [listed])
        XCTAssertEqual(log.deleted.first?.profileOwnership, Self.accountOwnership)
        XCTAssertEqual(log.renamed.first?.0, listed)
        XCTAssertEqual(log.renamed.first?.0.profileOwnership, Self.accountOwnership)
        XCTAssertEqual(log.renamed.first?.1, "Renamed")

        // An id the list does not show resolves to nothing, including after a profile switch.
        delete(UUID())
        try await snapshot.prepareForPrivateProfileTransition()
        delete(listed.id)
        rename(listed.id, "Renamed again")
        XCTAssertEqual(log.deleted.count, 1)
        XCTAssertEqual(log.renamed.count, 1)
    }

    // MARK: - Row text

    func testRowsShowTheDisplayTitleAndTheSavedLocation() {
        var session = Self.session()
        session.profileOwnership = Self.accountOwnership
        session.location = Self.location()
        XCTAssertNotEqual(session.title, "Zoom call", "The stored title carries the start time")

        let english = MeetingHomeRowText(session: session, language: .english)
        XCTAssertEqual(english.title, "Zoom call")
        XCTAssertEqual(english.title, session.displayTitle(language: .english))
        XCTAssertEqual(english.location, "10 Example Street, Sample City")
        XCTAssertEqual(english.editableTitleID, "account-a:\(session.id)")
        XCTAssertEqual(
            english.accessibilityLabel(status: "Completed", source: "Zoom"),
            "Zoom call, Completed, Zoom, 10 Example Street, Sample City"
        )

        let russian = MeetingHomeRowText(session: session, language: .russian)
        XCTAssertEqual(russian.location, "Примерная улица, 10, Тестовый город")
    }

    func testRowsWithoutAPlaceOrAnAccountUseTheGuestScope() {
        let session = Self.session()
        let text = MeetingHomeRowText(session: session, language: .english)
        XCTAssertNil(text.location)
        XCTAssertEqual(text.editableTitleID, "guest:\(session.id)")
        XCTAssertEqual(text.accessibilityLabel(status: "Completed", source: "Zoom"), "Zoom call, Completed, Zoom")

        var other = session
        other.profileOwnership = Self.accountOwnership
        XCTAssertNotEqual(MeetingHomeRowText(session: other, language: .english).editableTitleID, text.editableTitleID,
                          "The same meeting id under another profile gets a new title editor")
    }

    func testConcealedRowsHideTheSavedLocation() {
        var session = Self.session()
        session.profileOwnership = Self.accountOwnership
        session.requiresEncryptedPersistence = true
        session.location = Self.location()
        XCTAssertNil(MeetingHomeRowText(session: session, language: .english).location)
    }

    /// The parent's notes icon (#1432) hides from accessibility, so the row's label announces it last.
    func testRowsAnnounceNotesAfterTheirOtherDetails() {
        var session = Self.session()
        session.profileOwnership = Self.accountOwnership
        XCTAssertNil(MeetingHomeRowText(session: session, language: .english).notesMarker)

        session.notes = "Agenda"
        XCTAssertEqual(MeetingHomeRowText(session: session, language: .english).accessibilityLabel(status: "Completed", source: "Zoom"),
                       "Zoom call, Completed, Zoom, Has notes")
        session.location = Self.location()
        let english = MeetingHomeRowText(session: session, language: .english)
        XCTAssertEqual(english.accessibilityLabel(status: "Completed", source: "Zoom"),
                       "Zoom call, Completed, Zoom, 10 Example Street, Sample City, Has notes")
        let russian = MeetingHomeRowText(session: session, language: .russian).notesMarker
        XCTAssertNotNil(russian)
        XCTAssertNotEqual(russian, english.notesMarker, "The Russian row announces its notes in Russian")
    }

    /// The meeting list and the Dashboard's recent meetings show a length in the interface language.
    func testMeetingLengthUsesTheInterfaceLanguage() {
        let cases: [(duration: TimeInterval, english: String, russian: String)] = [
            (-5, "1m", "1 мин"),
            (45, "1m", "1 мин"),
            (59 * 60 + 59, "59m", "59 мин"),
            (60 * 60, "1h 0m", "1 ч 0 мин"),
            (2 * 3600 + 5 * 60 + 30, "2h 5m", "2 ч 5 мин"),
        ]
        for entry in cases {
            XCTAssertEqual(MeetingTimeText.duration(entry.duration, language: .english), entry.english)
            XCTAssertEqual(MeetingTimeText.duration(entry.duration, language: .russian), entry.russian)
        }
    }

    func testAFinishedRowSaysItsLengthAndHowManyPeopleSpoke() {
        var session = Self.session()
        session.endedAt = session.startedAt.addingTimeInterval(34 * 60)
        XCTAssertEqual(MeetingHomeRowText.lengthAndSpeakers(of: session, language: .english), ["34m"], "Nobody was told apart")

        for (count, english, russian) in [(1, "1 speaker", "1 участник"), (3, "3 speakers", "3 участника"), (5, "5 speakers", "5 участников")] {
            session.speakers = (0..<count).map {
                .init(id: UUID(), displayName: "Person \($0)", diarizationClusterID: nil, trackKind: .microphone, isLocalUser: false, identityCandidates: [])
            }
            XCTAssertEqual(MeetingHomeRowText.lengthAndSpeakers(of: session, language: .english), ["34m", english])
            XCTAssertEqual(MeetingHomeRowText.lengthAndSpeakers(of: session, language: .russian), ["34 мин", russian])
        }
    }

    // MARK: - Helpers

    private static func invokeAll(_ actions: MeetingHomeActions, session: MeetingSession) {
        actions.openMeeting(session.id)
        actions.startRecording()
        actions.retry(session.id)
        actions.revealAudio(session)
        actions.exportAudio(session)
        actions.exportTranscript(session, .markdown)
        actions.requestAudioDeletion(session.id)
        actions.requestDeletion(session.id)
        actions.rename(session.id, "Renamed")
        actions.recordAgain(session)
        actions.openIntegrations()
    }
}

@MainActor
private final class HomeActionLog {
    static let allActions = [
        "openMeeting", "startRecording", "retry", "revealAudio", "exportAudio", "exportTranscript",
        "requestAudioDeletion", "requestDeletion", "rename", "recordAgain", "openIntegrations",
    ]

    private(set) var calls: [String] = []

    var actions: MeetingHomeActions {
        MeetingHomeActions(
            openMeeting: { _ in self.calls.append("openMeeting") },
            startRecording: { self.calls.append("startRecording") },
            retry: { _ in self.calls.append("retry") },
            revealAudio: { _ in self.calls.append("revealAudio") },
            exportAudio: { _ in self.calls.append("exportAudio") },
            exportTranscript: { _, _ in self.calls.append("exportTranscript") },
            requestAudioDeletion: { _ in self.calls.append("requestAudioDeletion") },
            requestDeletion: { _ in self.calls.append("requestDeletion") },
            rename: { _, _ in self.calls.append("rename") },
            recordAgain: { _ in self.calls.append("recordAgain") },
            openIntegrations: { self.calls.append("openIntegrations") }
        )
    }
}

@MainActor
private final class ListedSessionLog {
    var deleted: [MeetingSession] = []
    var renamed: [(MeetingSession, String)] = []
}
