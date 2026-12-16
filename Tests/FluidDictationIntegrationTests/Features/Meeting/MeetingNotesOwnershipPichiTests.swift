import CoreMedia
@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Pichi: meeting notes (#1432) follow the profile-ownership rule of the other meeting edits. Notes
/// typed for a meeting shown in one profile never land in another profile's meeting with the same
/// ID, while recording or afterwards. The doubles below are smaller copies of the private ones in
/// MeetingRecoveryTests.swift, a parent file.
@MainActor
final class MeetingNotesOwnershipPichiTests: XCTestCase {
    private static let account = MeetingProfileOwnership(
        profileID: "synthetic-account", issuer: "https://identity.invalid/notes", subject: "notes",
        internalUserID: "notes", organizationID: "organization", workspaceID: "workspace"
    )

    func testNotesForAnotherProfilesMeetingAreRefusedAndNothingIsWritten() async throws {
        let directory = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = MeetingSessionStore(rootDirectory: directory)
        var meeting = self.completedSession()
        meeting.profileOwnership = Self.account
        try await store.create(meeting)
        let manifest = try await store.sessionDirectory(for: meeting.id).appendingPathComponent("session.json")
        let before = try Data(contentsOf: manifest)
        let coordinator = MeetingSessionCoordinator(store: store, capture: StubCaptureController(),
                                                    processing: StubProcessingController(), audioArbiter: StubArbiter())

        do {
            _ = try await coordinator.updateNotes(sessionID: meeting.id, to: "Typed for a guest meeting", expectedOwnership: .guest)
            XCTFail("Notes typed for a guest meeting must not reach the account meeting with the same ID")
        } catch { XCTAssertEqual(error as? AccountError, .staleOperation) }
        XCTAssertEqual(try Data(contentsOf: manifest), before, "A refused note writes nothing")

        let saved = try await coordinator.updateNotes(sessionID: meeting.id, to: "## Account notes\n", expectedOwnership: Self.account)
        XCTAssertEqual(saved.notes, "## Account notes")
        let reloaded = try await store.load(id: meeting.id)
        XCTAssertEqual(reloaded?.notes, "## Account notes")
        XCTAssertEqual(reloaded?.profileOwnership, Self.account)
    }

    func testLiveNotesWhileRecordingKeepTheOwnershipCheck() async throws {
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
        let coordinator = MeetingSessionCoordinator(store: store, capture: capture,
                                                    processing: StubProcessingController(), audioArbiter: StubArbiter(),
                                                    settings: try PichiMeetingEnglishSpeechSettings.make())
        let started = try await coordinator.startRecording(configuration: self.makeConfiguration())

        do {
            _ = try await coordinator.updateNotes(sessionID: started.id, to: "Typed for an account meeting", expectedOwnership: Self.account)
            XCTFail("Live notes for another profile's meeting must be refused")
        } catch { XCTAssertEqual(error as? AccountError, .staleOperation) }
        XCTAssertNil(coordinator.activeSession?.notes)
        let updated = try await coordinator.updateNotes(sessionID: started.id, to: "Agenda",
                                                        expectedOwnership: started.profileOwnership ?? .guest)
        XCTAssertEqual(updated.notes, "Agenda")
        XCTAssertEqual(coordinator.state, .recording(started.id), "A notes edit never stops capture")

        capture.stopResult = MeetingCaptureStopResult(tracks: [microphone], stoppedAt: Date())
        let completed = try await coordinator.stopAndTranscribe()
        XCTAssertEqual(completed.notes, "Agenda")
        let reloaded = try await store.load(id: started.id)
        XCTAssertEqual(reloaded?.notes, "Agenda", "Only the displayed owner's notes are saved")
    }

    private func makeTempDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeetingNotesOwnershipPichiTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func makeConfiguration() -> MeetingCaptureConfiguration {
        MeetingCaptureConfiguration(
            mode: .inRoom,
            title: "Synthetic notes meeting",
            microphone: MeetingMicrophoneIdentity(captureDeviceID: "mic-1", displayName: "Mic")
        )
    }

    private func makeTimebase() -> MeetingTimebaseMetadata {
        MeetingTimebaseMetadata(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil)
    }

    private func completedSession() -> MeetingSession {
        var session = MeetingSession(configuration: self.makeConfiguration(), startedAt: Date(timeIntervalSinceNow: -3600),
                                     timebase: self.makeTimebase())
        session.state = .completed
        session.endedAt = session.startedAt.addingTimeInterval(60)
        session.audioTracks = [self.makeMicrophoneTrack(chunks: [])]
        return session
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
