@testable import FluidVoice_Debug
import XCTest

/// Pichi: a private profile switch never ends or hides a recording in progress, and once the coordinator is
/// quiet it drops only its in-memory projections while the stored meeting stays in its own profile.
@MainActor
final class PichiMeetingCoordinatorProfileTransitionTests: XCTestCase {
    private var directory: URL!
    private var previous: PrivateProfileSnapshot!
    private var previousAdmitted = true

    override func setUp() async throws {
        self.directory = PichiMeetingUIFixtures.temporaryDirectory("PichiMeetingCoordinatorProfileTransitionTests")
        self.previous = PrivateProfileStorage.current
        self.previousAdmitted = PrivateProfileStorage.acceptsNewWork
        // Guest mode: a recording in a bare store belongs to the guest profile.
        PrivateProfileStorage.select(try PrivateProfileStorage.proposed(context: nil, generation: UUID()))
    }

    override func tearDown() async throws {
        PrivateProfileStorage.select(self.previous)
        if !self.previousAdmitted { PrivateProfileStorage.closeAdmission() }
        try? FileManager.default.removeItem(at: self.directory)
    }

    func testTransitionWaitsForTheRecordingThenClearsOnlyInMemoryState() async throws {
        let store = MeetingSessionStore(rootDirectory: self.directory)
        let capture = PichiMeetingUIStubCapture()
        let microphone = PichiMeetingUICoordinators.microphoneTrack()
        capture.startResult = MeetingCaptureStartResult(tracks: [microphone], firstPresentationTime: nil)
        capture.stopResult = MeetingCaptureStopResult(tracks: [microphone], stoppedAt: Date())
        let coordinator = try PichiMeetingUICoordinators.make(store: store, capture: capture)
        let configuration = MeetingCaptureConfiguration(
            mode: .inRoom, title: "Planning", languageCode: "en",
            microphone: MeetingMicrophoneIdentity(captureDeviceID: "mic", displayName: "Mic")
        )

        let started = try await coordinator.startRecording(configuration: configuration)
        XCTAssertFalse(coordinator.isQuiescent)
        do {
            try await coordinator.prepareForPrivateProfileTransition()
            XCTFail("A profile switch must not run over a recording")
        } catch {
            guard case MeetingCoordinatorError.activityInProgress = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(coordinator.activeSession?.id, started.id, "The refused switch leaves the recording alone")
        XCTAssertTrue(coordinator.isRecording)

        _ = try await coordinator.stopAndTranscribe()
        XCTAssertTrue(coordinator.isQuiescent)
        XCTAssertNotNil(coordinator.latestCompletedSession)

        try await coordinator.prepareForPrivateProfileTransition()

        XCTAssertNil(coordinator.activeSession)
        XCTAssertNil(coordinator.latestCompletedSession, "The finished meeting is no longer projected for the next profile")
        XCTAssertEqual(coordinator.state, .idle)
        let stored = try await store.load(id: started.id)
        XCTAssertNotNil(stored, "The meeting stays stored in its own profile")
    }
}
