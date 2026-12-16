import CoreMedia
@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Pichi: the meeting notes editor (#1432) across profile switches. Notes are saved for the profile
/// that owned the meeting when they were typed: just before a switch they still reach it, and
/// afterwards they never land in another profile's meeting with the same ID.
@MainActor
final class MeetingNotesPichiTests: XCTestCase {
    private static let accountA = MeetingProfileOwnership(
        profileID: "synthetic-account-a", issuer: "https://identity.invalid/notes", subject: "a",
        internalUserID: "a", organizationID: nil, workspaceID: nil
    )
    private static let accountB = MeetingProfileOwnership(
        profileID: "synthetic-account-b", issuer: "https://identity.invalid/notes", subject: "b",
        internalUserID: "b", organizationID: nil, workspaceID: nil
    )

    // MARK: - Profile switch

    /// The profile boundary saves an edit still waiting for the debounce, for the outgoing profile,
    /// through the meeting view's own model, and the home list learns of it.
    func testNotesTypedJustBeforeAProfileSwitchAreSavedForTheOutgoingProfile() async throws {
        let directory = Self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = MeetingSessionStore(rootDirectory: directory)
        var meeting = Self.completedSession()
        meeting.profileOwnership = Self.accountA
        try await store.create(meeting)
        let history = MeetingHistorySnapshot { [] }
        let notes = MeetingNotesModel.meetingView(coordinator: Self.makeCoordinator(store: store), historySnapshot: history)
        notes.show(meeting)
        notes.text = "Typed a moment before switching"

        await notes.saveBeforePrivateProfileTransition()

        let saved = try await store.load(id: meeting.id)
        XCTAssertEqual(saved?.notes, "Typed a moment before switching")
        XCTAssertEqual(saved?.profileOwnership, Self.accountA)
        XCTAssertEqual(history.sessions.map(\.notes), ["Typed a moment before switching"], "The home list's notes icon follows the save")
        XCTAssertNil(notes.saveError)
    }

    /// The editor still shows profile A's meeting when its save runs, but the store now answers
    /// for profile B, which holds a meeting with the same ID. The save is refused and writes
    /// nothing; the editor keeps A's text unsaved and reports the failure.
    func testNotesTypedForOneProfileAreNotWrittenAfterASwitchToAnother() async throws {
        let directory = Self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = MeetingSessionStore(rootDirectory: directory)
        var shownBeforeSwitch = Self.completedSession()
        shownBeforeSwitch.profileOwnership = Self.accountA
        var storedAfterSwitch = shownBeforeSwitch
        storedAfterSwitch.profileOwnership = Self.accountB
        storedAfterSwitch.notes = "Profile B's agenda"
        try await store.create(storedAfterSwitch)
        let manifest = try await store.sessionDirectory(for: storedAfterSwitch.id).appendingPathComponent("session.json")
        let before = try Data(contentsOf: manifest)
        let history = MeetingHistorySnapshot { [] }
        let notes = MeetingNotesModel.meetingView(coordinator: Self.makeCoordinator(store: store), historySnapshot: history)

        notes.show(shownBeforeSwitch)
        notes.text = "Typed for profile A"
        await notes.flushAndWait()

        XCTAssertEqual(try Data(contentsOf: manifest), before, "Profile B's meeting with the same ID is not written")
        let reloaded = try await store.load(id: storedAfterSwitch.id)
        XCTAssertEqual(reloaded?.notes, "Profile B's agenda")
        XCTAssertEqual(notes.text, "Typed for profile A", "The refused text stays in the editor, unsaved")
        XCTAssertNotNil(notes.saveError)
        XCTAssertTrue(history.sessions.isEmpty, "A refused save never reaches the home list")
    }

    /// The same meeting ID under another profile is another document: its editor never shows or
    /// saves the first profile's unsaved text, which returns only to its own meeting.
    func testAnotherProfilesMeetingWithTheSameIDIsAnotherDocument() async throws {
        var sessionA = Self.completedSession()
        sessionA.profileOwnership = Self.accountA
        var sessionB = sessionA
        sessionB.profileOwnership = Self.accountB
        sessionB.notes = "Profile B's agenda"
        let (meetingA, meetingB) = (sessionA, sessionB)
        var saves: [MeetingProfileOwnership] = []
        // The switch has happened: the store answers for profile B and refuses other owners.
        var storeOwner = Self.accountB
        let offeredToA = self.expectation(description: "A's text is saved for A's meeting only")
        offeredToA.assertForOverFulfill = false
        let notes = MeetingNotesModel(debounce: .seconds(10)) { _, text, owner in
            saves.append(owner)
            guard owner == storeOwner else {
                offeredToA.fulfill()
                throw AccountError.staleOperation
            }
            var saved = owner == Self.accountA ? meetingA : meetingB
            saved.notes = MeetingSession.normalizedNotes(text)
            return saved
        }

        notes.show(meetingA)
        notes.text = "Profile A's private agenda"
        notes.show(meetingB)
        XCTAssertEqual(notes.text, "Profile B's agenda", "B's editor never shows A's unsaved text")
        await self.fulfillment(of: [offeredToA], timeout: 5)
        XCTAssertEqual(saves, [Self.accountA], "Leaving A's meeting saves its text for A only")

        // Back in profile A, its unsaved text returns to its own meeting and saves there.
        storeOwner = Self.accountA
        notes.show(meetingA)
        XCTAssertEqual(notes.text, "Profile A's private agenda")
        await notes.flushAndWait()
        XCTAssertEqual(saves, [Self.accountA, Self.accountA])
        XCTAssertNil(notes.saveError)
    }

    // MARK: - Document section

    func testResumedNotesYieldOnlyToThisMeetingsActiveSummary() {
        let shown = UUID()
        XCTAssertEqual(MeetingResultCanvas.visibleDocumentSection(selected: .notes, sessionID: shown, activeSummarySessionID: nil), .notes)
        XCTAssertEqual(MeetingResultCanvas.visibleDocumentSection(selected: .notes, sessionID: shown, activeSummarySessionID: UUID()), .notes)
        XCTAssertEqual(MeetingResultCanvas.visibleDocumentSection(selected: .notes, sessionID: shown, activeSummarySessionID: shown), .summary)
    }

    // MARK: - Helpers

    private static func makeCoordinator(store: MeetingSessionStore) -> MeetingSessionCoordinator {
        MeetingSessionCoordinator(store: store, capture: NotesCaptureStub(), processing: NotesProcessingStub(),
                                  audioArbiter: NotesArbiterStub())
    }

    private static func makeTempDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeetingNotesPichiTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private static func completedSession() -> MeetingSession {
        let timebase = MeetingTimebaseMetadata(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1,
                                               firstPresentationTime: nil)
        var session = MeetingSession(
            configuration: MeetingCaptureConfiguration(
                mode: .inRoom,
                title: "Synthetic notes meeting",
                microphone: MeetingMicrophoneIdentity(captureDeviceID: "mic-1", displayName: "Mic")
            ),
            startedAt: Date(timeIntervalSinceNow: -3600),
            timebase: timebase
        )
        session.state = .completed
        session.endedAt = session.startedAt.addingTimeInterval(60)
        session.audioTracks = [MeetingAudioTrack(id: UUID(), kind: .microphone, sourceIdentifier: "mic-1", sourceDisplayName: "Mic",
                                                 format: nil, timebase: timebase, health: .waiting, chunks: [])]
        return session
    }
}

/// Notes edits take the coordinator's gated path only; capture and processing never start.
private final class NotesCaptureStub: MeetingCaptureControlling, @unchecked Sendable {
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
        throw CancellationError()
    }

    func shutdownForTermination() async {}
}

private final class NotesProcessingStub: MeetingProcessingControlling {
    func process(
        session: MeetingSession,
        sessionDirectory: URL,
        progress: @escaping @MainActor (MeetingProcessingStage) -> Void
    ) async throws -> MeetingProcessingResult {
        throw CancellationError()
    }
}

@MainActor
private final class NotesArbiterStub: MeetingAudioActivityArbitrating {
    func acquireMeetingCapture() async throws -> MeetingAudioActivityLease {
        throw CancellationError()
    }

    func release(_ lease: MeetingAudioActivityLease) async {}
}
