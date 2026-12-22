import CoreMedia
import CryptoKit
@testable import FluidVoice_Debug
import Foundation
import XCTest

/// The retention sweep runs at every launch and after every recording. It needs the folder of each
/// finished meeting, never its sound: hashing the whole audio library there cost disk and battery.
@MainActor
final class MeetingRetentionSweepAudioReadsTests: XCTestCase {
    func testSweepAndRenameOfFinishedMeetingsReadNoSavedAudio() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeetingRetentionSweepAudioReadsTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "MeetingRetentionSweepAudioReads.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        settings.meetingAudioRetentionPolicy = .days30

        let counter = AudioReadCounter()
        let store = MeetingSessionStore(rootDirectory: directory, fileManager: counter)
        var meetings: [MeetingSession] = []
        for index in 0..<3 {
            let meeting = try self.finishedMeeting(title: "Synthetic meeting \(index)", in: directory)
            try await store.create(meeting)
            try self.writeAudio(of: meeting, in: directory)
            meetings.append(meeting)
        }
        // A crash before cache removal leaves working text behind; the sweep must still find it.
        let residue = directory.appendingPathComponent(meetings[0].id.uuidString)
            .appendingPathComponent(MeetingRetainedProcessingCheckpoint.fileName)
        try Data("synthetic working state".utf8).write(to: residue)
        let coordinator = MeetingSessionCoordinator(store: store, capture: StubCaptureController(),
                                                    processing: StubProcessingController(), audioArbiter: StubArbiter(),
                                                    settings: settings)

        await coordinator.sweepExpiredAudio()
        XCTAssertEqual(counter.audioReads, 0, "The sweep looks up folders only")
        XCTAssertFalse(FileManager.default.fileExists(atPath: residue.path), "Leftover working state is still removed")

        _ = try await coordinator.renameSession(sessionID: meetings[1].id, to: "Renamed", expectedOwnership: .guest)
        XCTAssertEqual(counter.audioReads, 0, "A rename reads no audio")

        // The control: opening a recording for playback still verifies its audio.
        let source = try await store.loadExistingSource(id: meetings[2].id, expectedOwnership: .guest)
        XCTAssertEqual(source?.session.audioTracks.first?.chunks.first?.finalizationState, .finalized)
        XCTAssertEqual(counter.audioReads, 1)
    }

    private static let audio = Data(repeating: 7, count: 4_096)
    private static let audioPath = "tracks/microphone/chunk_0.caf"

    private func finishedMeeting(title: String, in directory: URL) throws -> MeetingSession {
        let timebase = MeetingTimebaseMetadata(startedHostTime: 0, machTimebaseNumerator: 1,
                                               machTimebaseDenominator: 1, firstPresentationTime: nil)
        let hash = SHA256.hash(data: Self.audio).map { String(format: "%02x", $0) }.joined()
        var chunk = MeetingAudioChunk(
            id: UUID(), sequence: 0, relativeFilePath: Self.audioPath,
            presentationStart: MeetingMediaTime(value: 0, timescale: 1), presentationEnd: MeetingMediaTime(value: 1, timescale: 1),
            discontinuities: [], sha256: hash, byteCount: Int64(Self.audio.count), finalizationState: .finalized
        )
        chunk.captureAnalysisAsset = .init(role: .captureAnalysis, encoding: .linearPCMFloat32CAFV1, presence: .ready,
                                           relativeFilePath: Self.audioPath, byteCount: Int64(Self.audio.count),
                                           sha256: hash, sampleRate: 1_000, channelCount: 1, frameCount: 1_000)
        var session = MeetingSession(
            configuration: .init(mode: .inRoom, title: title, microphone: .init(captureDeviceID: "mic-1", displayName: "Mic")),
            startedAt: Date(timeIntervalSinceNow: -3600), timebase: timebase
        )
        session.state = .completed
        session.endedAt = session.startedAt.addingTimeInterval(60)
        session.transcriptIsComplete = true
        session.profileOwnership = .guest
        session.audioTracks = [MeetingAudioTrack(id: UUID(), kind: .microphone, sourceIdentifier: "mic-1", sourceDisplayName: "Mic",
                                                 format: nil, timebase: timebase, health: .waiting, chunks: [chunk])]
        return session
    }

    private func writeAudio(of session: MeetingSession, in directory: URL) throws {
        let file = directory.appendingPathComponent(session.id.uuidString).appendingPathComponent(Self.audioPath)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.audio.write(to: file)
    }
}

/// The store looks up the size of an audio file right before it hashes the whole file.
private final nonisolated class AudioReadCounter: FileManager, @unchecked Sendable {
    private let lock = NSLock()
    private var reads = 0
    var audioReads: Int { self.lock.withLock { self.reads } }

    override func attributesOfItem(atPath path: String) throws -> [FileAttributeKey: Any] {
        if path.hasSuffix(".caf") { self.lock.withLock { self.reads += 1 } }
        return try super.attributesOfItem(atPath: path)
    }
}

private final class StubCaptureController: MeetingCaptureControlling, @unchecked Sendable {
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
        MeetingCaptureStopResult(tracks: [], stoppedAt: Date())
    }

    func shutdownForTermination() async {}
}

private final class StubProcessingController: MeetingProcessingControlling {
    func process(
        session: MeetingSession,
        sessionDirectory: URL,
        progress: @escaping @MainActor (MeetingProcessingStage) -> Void
    ) async throws -> MeetingProcessingResult {
        throw CancellationError()
    }
}

@MainActor
private final class StubArbiter: MeetingAudioActivityArbitrating {
    func acquireMeetingCapture() async throws -> MeetingAudioActivityLease {
        MeetingAudioActivityLease(id: UUID())
    }

    func release(_ lease: MeetingAudioActivityLease) async {}
}
