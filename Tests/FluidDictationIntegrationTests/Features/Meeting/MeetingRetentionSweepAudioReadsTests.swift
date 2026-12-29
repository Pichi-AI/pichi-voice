import CoreMedia
import CryptoKit
@testable import FluidVoice_Debug
import Foundation
import XCTest

/// The retention sweep runs at every launch and after every recording. It needs the folder of each
/// finished meeting, never its sound: hashing the whole audio library there cost disk and battery.
@MainActor
final class MeetingRetentionSweepAudioReadsTests: XCTestCase {
    func testScreenMovieSurvivesBothAudioPoliciesAndManualAudioDeletionButNotMeetingDeletion() async throws {
        for policy in [MeetingAudioRetentionPolicy.afterTranscription, .days7] {
            let library = try await self.library(meetings: 1, startedAgo: 90 * 86_400)
            library.settings.meetingAudioRetentionPolicy = policy
            let ordinary = try XCTUnwrap(library.meetings.first)
            let configuration = MeetingCaptureConfiguration(mode: .inRoom, title: "Screen", microphone: .init(captureDeviceID: "", displayName: ""))
            var screen = MeetingSession(configuration: configuration, startedAt: ordinary.startedAt, timebase: ordinary.timebase)
            screen.isScreenRecording = true
            screen.profileOwnership = .guest
            screen.endedAt = ordinary.endedAt
            screen.state = .completed
            let original = library.directory.appendingPathComponent("synthetic.mov")
            let bytes = Data("synthetic movie with embedded audio".utf8)
            try bytes.write(to: original)
            try await library.store.createScreenRecording(screen, movie: original) { true }
            let directory = try await library.store.sessionDirectory(for: screen.id)
            let movie = MeetingWindowMovie.url(in: directory)
            XCTAssertFalse(library.coordinator.canDeleteAudio(of: screen))
            await library.coordinator.sweepExpiredAudio()
            let swept = try await library.store.loadTranscript(id: ordinary.id)
            XCTAssertNotNil(swept?.retention.audioDeletedAt)
            do {
                try await library.coordinator.deleteAudio(sessionID: screen.id, expectedOwnership: .guest)
                XCTFail("The embedded sound cannot be removed separately")
            } catch let error as CocoaError {
                XCTAssertEqual(error.code, .featureUnsupported)
            }
            let kept = try await library.store.loadTranscript(id: screen.id)
            XCTAssertNil(try XCTUnwrap(kept).retention.audioDeletedAt)
            XCTAssertEqual(try Data(contentsOf: movie), bytes)

            // Even a stale deletion mark must never send the standalone directory to leftover-audio cleanup.
            screen.retention.audioDeletedAt = Date()
            try await library.store.save(screen)
            let marker = directory.appendingPathComponent("tracks/synthetic.marker")
            try bytes.write(to: marker)
            await library.coordinator.sweepExpiredAudio()
            XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
            try await library.coordinator.deleteSession(id: screen.id, expectedOwnership: .guest)
            XCTAssertFalse(FileManager.default.fileExists(atPath: movie.path))
            XCTAssertEqual(try Data(contentsOf: original), bytes)
        }
    }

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

    /// A change of account waits until the sweep has read the library. A sweep that found something to remove forgot it.
    func testAProfileChangeDuringASweepThatRemovesFilesGoesOn() async throws {
        let library = try await self.library(meetings: 1, startedAgo: 3600)
        let residue = library.directory.appendingPathComponent(library.meetings[0].id.uuidString)
            .appendingPathComponent(MeetingRetainedProcessingCheckpoint.fileName)
        try Data("synthetic working state".utf8).write(to: residue)
        library.files.holdNextListing()

        let sweep = Task { await library.coordinator.sweepExpiredAudio() }
        let isReading = await self.waitUntil { library.files.isHoldingListing }
        XCTAssertTrue(isReading)
        var didChange = false
        Task { @MainActor in
            try? await library.coordinator.prepareForPrivateProfileTransition()
            didChange = true
        }
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(didChange, "The change waits for the read")
        library.files.releaseListing()
        await sweep.value

        let finished = await self.waitUntil { didChange }
        XCTAssertTrue(finished, "The change was never told that the read is over")
        XCTAssertFalse(FileManager.default.fileExists(atPath: residue.path))
    }

    /// The sweep holds the gate a quit waits for. It stops at the meeting it is at; the next launch removes the rest.
    func testAQuitDoesNotWaitForTheWholeSweep() async throws {
        let library = try await self.library(meetings: 12, startedAgo: 90 * 86_400)
        library.files.removalDelay = 0.3

        let sweep = Task { await library.coordinator.sweepExpiredAudio() }
        let isRemoving = await self.waitUntil { library.files.removals > 0 }
        XCTAssertTrue(isRemoving)
        let started = ContinuousClock.now
        await library.coordinator.shutdownForTermination()
        let waited = started.duration(to: .now)
        await sweep.value

        XCTAssertLessThan(waited, .seconds(1.5))
        XCTAssertLessThan(library.files.removals, 6, "The rest waits for the next launch")
        library.files.removalDelay = 0
        let next = MeetingSessionCoordinator(store: library.store, capture: StubCaptureController(),
                                             processing: StubProcessingController(), audioArbiter: StubArbiter(),
                                             settings: library.settings)
        await next.sweepExpiredAudio()
        XCTAssertEqual(library.files.removals, 12, "Nothing is forgotten")
    }

    private struct Library {
        let directory: URL
        let files: SlowFileManager
        let store: MeetingSessionStore
        let settings: SettingsStore
        let coordinator: MeetingSessionCoordinator
        let meetings: [MeetingSession]
    }

    private func library(meetings count: Int, startedAgo: TimeInterval) async throws -> Library {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeetingRetentionSweepAudioReadsTests-\(UUID().uuidString)", isDirectory: true)
        let suite = "MeetingRetentionSweepAudioReads.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        self.addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let settings = SettingsStore(defaults: defaults)
        settings.meetingAudioRetentionPolicy = .days30
        let files = SlowFileManager()
        let store = MeetingSessionStore(rootDirectory: directory, fileManager: files)
        var meetings: [MeetingSession] = []
        for index in 0..<count {
            let meeting = try self.finishedMeeting(title: "Synthetic meeting \(index)", in: directory, startedAgo: startedAgo)
            try await store.create(meeting)
            try self.writeAudio(of: meeting, in: directory)
            meetings.append(meeting)
        }
        let coordinator = MeetingSessionCoordinator(store: store, capture: StubCaptureController(),
                                                    processing: StubProcessingController(), audioArbiter: StubArbiter(),
                                                    settings: settings)
        return Library(directory: directory, files: files, store: store, settings: settings,
                       coordinator: coordinator, meetings: meetings)
    }

    private func waitUntil(_ predicate: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(5)
        while !predicate(), Date() < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        return predicate()
    }

    private static let audio = Data(repeating: 7, count: 4_096)
    private static let audioPath = "tracks/microphone/chunk_0.caf"

    private func finishedMeeting(title: String, in directory: URL, startedAgo: TimeInterval = 3600) throws -> MeetingSession {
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
            startedAt: Date(timeIntervalSinceNow: -startedAgo), timebase: timebase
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

/// Holds one listing of the library, or makes every removal of saved audio slow.
private final nonisolated class SlowFileManager: FileManager, @unchecked Sendable {
    private let lock = NSLock()
    private let gate = DispatchSemaphore(value: 0)
    private var holdsListing = false
    private var holding = false
    private var delay: TimeInterval = 0
    private var removed = 0
    var isHoldingListing: Bool { self.lock.withLock { self.holding } }
    var removals: Int { self.lock.withLock { self.removed } }
    var removalDelay: TimeInterval {
        get { self.lock.withLock { self.delay } }
        set { self.lock.withLock { self.delay = newValue } }
    }

    func holdNextListing() { self.lock.withLock { self.holdsListing = true } }
    func releaseListing() { self.gate.signal() }

    override func contentsOfDirectory(at url: URL, includingPropertiesForKeys keys: [URLResourceKey]?,
                                      options mask: DirectoryEnumerationOptions = []) throws -> [URL] {
        let holds = self.lock.withLock {
            guard self.holdsListing else { return false }
            self.holdsListing = false
            self.holding = true
            return true
        }
        if holds { self.gate.wait() }
        return try super.contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: mask)
    }

    override func removeItem(at url: URL) throws {
        if url.lastPathComponent == "tracks" {
            let delay = self.lock.withLock {
                self.removed += 1
                return self.delay
            }
            Thread.sleep(forTimeInterval: delay)
        }
        try super.removeItem(at: url)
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
