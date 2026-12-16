import CoreMedia
@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Pichi: choosing or declining the calendar meeting of a recording (#1444) follows the profile-ownership
/// rule of the other meeting edits. A choice made on screen for one profile's recording never changes
/// another profile's meeting, and a refused choice never stops capture. The doubles below are copies of
/// the private ones in MeetingNotesOwnershipPichiTests.swift.
@MainActor
final class MeetingCalendarOwnershipPichiTests: XCTestCase {
    private static let account = MeetingProfileOwnership(
        profileID: "synthetic-account", issuer: "https://identity.invalid/calendar", subject: "calendar",
        internalUserID: "calendar", organizationID: "organization", workspaceID: "workspace"
    )

    func testCalendarChoiceForAnotherProfilesRecordingIsRefusedWhileCaptureContinues() async throws {
        let previous = PrivateProfileStorage.current
        let previousAdmitted = PrivateProfileStorage.acceptsNewWork
        defer {
            PrivateProfileStorage.select(previous)
            if !previousAdmitted { PrivateProfileStorage.closeAdmission() }
        }
        // Guest mode: a recording in an ownerless store belongs to the guest profile.
        PrivateProfileStorage.select(try PrivateProfileStorage.proposed(context: nil, generation: UUID()))
        let directory = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = MeetingSessionStore(rootDirectory: directory)
        let capture = StubCaptureController()
        let microphone = self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])
        capture.startResult = MeetingCaptureStartResult(tracks: [microphone], firstPresentationTime: nil)
        // Calendar reading stays off, so only the explicit choices below can link a meeting.
        let coordinator = MeetingSessionCoordinator(store: store, capture: capture,
                                                    processing: StubProcessingController(), audioArbiter: StubArbiter(),
                                                    settings: try PichiMeetingEnglishSpeechSettings.make(),
                                                    isCalendarEnabled: { false })
        let started = try await coordinator.startRecording(configuration: self.makeConfiguration())
        let event = MeetingCalendarEvent(id: "synthetic-event", calendarID: "synthetic-calendar", title: "Synthetic review",
                                         start: started.startedAt, end: started.startedAt.addingTimeInterval(1800), attendees: [])

        do {
            _ = try await coordinator.chooseCalendarEvent(event, sessionID: started.id, expectedOwnership: Self.account)
            XCTFail("A calendar choice for another profile's recording must be refused")
        } catch { XCTAssertEqual(error as? AccountError, .staleOperation) }
        do {
            _ = try await coordinator.declineCalendarEvent(sessionID: started.id, expectedOwnership: Self.account)
            XCTFail("Declining the meeting of another profile's recording must be refused")
        } catch { XCTAssertEqual(error as? AccountError, .staleOperation) }
        XCTAssertNil(coordinator.activeSession?.calendarLink)
        XCTAssertNil(coordinator.activeSession?.calendarLinkDeclined)
        let saved = try await store.load(id: started.id)
        XCTAssertNil(saved?.calendarLink, "A refused choice writes nothing")
        XCTAssertEqual(coordinator.state, .recording(started.id), "A refused choice never stops capture")

        let owner = started.profileOwnership ?? .guest
        let chosen = try await coordinator.chooseCalendarEvent(event, sessionID: started.id, expectedOwnership: owner)
        XCTAssertEqual(chosen.calendarLink?.event.id, event.id)
        XCTAssertEqual(chosen.calendarLink?.source, .user)
        let declined = try await coordinator.declineCalendarEvent(sessionID: started.id, expectedOwnership: owner)
        XCTAssertNil(declined.calendarLink)
        XCTAssertEqual(declined.calendarLinkDeclined, true)
        XCTAssertEqual(coordinator.state, .recording(started.id), "Calendar choices never stop capture")

        capture.stopResult = MeetingCaptureStopResult(tracks: [microphone], stoppedAt: Date())
        let completed = try await coordinator.stopAndTranscribe()
        XCTAssertEqual(completed.calendarLinkDeclined, true)
        let reloaded = try await store.load(id: started.id)
        XCTAssertNil(reloaded?.calendarLink)
        XCTAssertEqual(reloaded?.calendarLinkDeclined, true, "Only the displayed owner's choice is saved")
    }

    private func makeTempDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeetingCalendarOwnershipPichiTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func makeConfiguration() -> MeetingCaptureConfiguration {
        MeetingCaptureConfiguration(
            mode: .inRoom,
            title: "Synthetic calendar meeting",
            microphone: MeetingMicrophoneIdentity(captureDeviceID: "mic-1", displayName: "Mic")
        )
    }

    private func makeTimebase() -> MeetingTimebaseMetadata {
        MeetingTimebaseMetadata(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil)
    }

    private func makeFinalizedChunk() -> MeetingAudioChunk {
        MeetingAudioChunk(
            id: UUID(),
            sequence: 0,
            relativeFilePath: "tracks/microphone/chunk_0.caf",
            presentationStart: MeetingMediaTime(value: 0, timescale: 1000),
            presentationEnd: MeetingMediaTime(value: 1000, timescale: 1000),
            discontinuities: [],
            sha256: "abc123",
            byteCount: 128,
            finalizationState: .finalized
        )
    }

    private func makeMicrophoneTrack(chunks: [MeetingAudioChunk]) -> MeetingAudioTrack {
        MeetingAudioTrack(
            id: UUID(),
            kind: .microphone,
            sourceIdentifier: "mic-1",
            sourceDisplayName: "Mic",
            format: nil,
            timebase: self.makeTimebase(),
            health: .waiting,
            chunks: chunks
        )
    }
}

private final class StubCaptureController: MeetingCaptureControlling, @unchecked Sendable {
    var startResult = MeetingCaptureStartResult(tracks: [], firstPresentationTime: nil)
    var stopResult: MeetingCaptureStopResult?

    func preflightPermissions() async throws {}

    func start(
        session: MeetingSession,
        configuration: MeetingCaptureConfiguration,
        sessionDirectory: URL,
        eventHandler: @escaping @Sendable (MeetingCaptureEvent) -> Void,
        liveAudioHandler: (@Sendable (MeetingAudioTrackKind, CMSampleBuffer) -> Void)?
    ) async throws -> MeetingCaptureStartResult {
        self.startResult
    }

    func stop(sessionID: MeetingSessionID) async throws -> MeetingCaptureStopResult {
        self.stopResult ?? MeetingCaptureStopResult(tracks: [], stoppedAt: Date())
    }

    func shutdownForTermination() async {}
}

private final class StubProcessingController: MeetingProcessingControlling {
    func process(
        session: MeetingSession,
        sessionDirectory: URL,
        progress: @escaping @MainActor (MeetingProcessingStage) -> Void
    ) async throws -> MeetingProcessingResult {
        MeetingProcessingResult(
            speakers: [],
            segments: [],
            attempt: MeetingProcessingAttempt(
                id: UUID(),
                startedAt: Date(),
                completedAt: Date(),
                stage: .completed,
                pipelineVersion: MeetingProcessingPipeline.pipelineVersion,
                asrProvider: nil,
                asrModel: nil,
                diarizationModel: nil,
                lastCompletedTrackID: nil,
                errorCode: nil
            )
        )
    }
}

@MainActor
private final class StubArbiter: MeetingAudioActivityArbitrating {
    func acquireMeetingCapture() async throws -> MeetingAudioActivityLease {
        MeetingAudioActivityLease(id: UUID())
    }

    func release(_ lease: MeetingAudioActivityLease) async {}
}
