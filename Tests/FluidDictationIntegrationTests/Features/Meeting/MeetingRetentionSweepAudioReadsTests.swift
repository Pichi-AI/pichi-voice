import CoreMedia
import CryptoKit
@testable import FluidVoice_Debug
import Foundation
import XCTest

/// The retention sweep runs at every launch and after every recording. It needs the folder of each
/// finished meeting, never its sound: hashing the whole audio library there cost disk and battery.
@MainActor
final class MeetingRetentionSweepAudioReadsTests: XCTestCase {
    func testManualAudioDeletionUpdatesOnlyLoadedHistoryExactlyOnce() async throws {
        let library = try await self.library(meetings: 1, startedAgo: 60)
        let coordinator = library.coordinator
        let store = library.store
        let session = try XCTUnwrap(library.meetings.first)
        let history = MeetingHistorySnapshot(store: store)
        await history.refresh()
        let unread = MeetingHistorySnapshot(store: store)
        var changes = 0
        let observation = coordinator.audioDeletionSaved.sink { saved in
            changes += 1
            XCTAssertTrue(history.applyAudioDeletion(saved))
            XCTAssertFalse(unread.applyAudioDeletion(saved))
        }
        defer { observation.cancel() }
        XCTAssertFalse(history.applyAudioDeletion(session))
        let result = try await coordinator.deleteAudio(sessionID: session.id, expectedOwnership: .guest)
        XCTAssertEqual(changes, 1)
        XCTAssertEqual(history.sessions.first?.retention.audioDeletedAt, result.retention.audioDeletedAt)
        XCTAssertTrue(unread.sessions.isEmpty)

        _ = try await coordinator.deleteAudio(sessionID: session.id, expectedOwnership: .guest)
        XCTAssertEqual(changes, 1)
        await coordinator.shutdownForTermination()
    }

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

    func testRetentionChangesThatCanExpireSavedAudioRequireConfirmation() throws {
        typealias Policy = MeetingAudioRetentionPolicy
        let expected: [Policy: Set<Policy>] = [
            .never: [.days30, .days7, .afterTranscription],
            .days30: [.days7, .afterTranscription],
            .days7: [.afterTranscription],
            .afterTranscription: [.days7, .days30]
        ]
        XCTAssertEqual(Set(expected.keys), Set(Policy.allCases))
        for from in Policy.allCases {
            let requested = Set(Policy.allCases.filter { from.requiresConfirmation(to: $0) })
            XCTAssertEqual(requested, try XCTUnwrap(expected[from]), "Changing from \(from)")
            for target in requested {
                XCTAssertTrue(target.changeConfirmationTitle.contains(AppLocalization.text(target.displayName)))
                XCTAssertFalse(target.changeConfirmationMessage.isEmpty)
            }
        }
        XCTAssertNotEqual(Policy.days7.changeConfirmationMessage, Policy.afterTranscription.changeConfirmationMessage)
    }

    func testSweepVerifiesSavedAudioAndManifestBeforeAndAfterReopening() async throws {
        let cases: [(MeetingAudioRetentionPolicy, TimeInterval, Bool)] = [
            (.never, 365 * 24 * 60 * 60 + 60, false),
            (.afterTranscription, 60, true)
        ]
        for (policy, startedAgo, shouldDelete) in cases {
            let library = try await self.library(meetings: 1, startedAgo: startedAgo)
            let session = try XCTUnwrap(library.meetings.first)
            let audio = library.directory.appendingPathComponent(session.id.uuidString).appendingPathComponent(Self.audioPath)
            XCTAssertTrue(FileManager.default.fileExists(atPath: audio.path), policy.rawValue)
            library.settings.meetingAudioRetentionPolicy = policy
            await library.coordinator.sweepExpiredAudio()

            XCTAssertEqual(library.settings.meetingAudioRetentionPolicy, policy)
            XCTAssertEqual(library.coordinator.retentionSweepRevision, shouldDelete ? 1 : 0, policy.rawValue)
            XCTAssertEqual(FileManager.default.fileExists(atPath: audio.path), !shouldDelete, policy.rawValue)
            // Check the saved decision before a full restore can reconcile missing audio.
            let manifest = try await library.store.loadTranscript(id: session.id)
            let saved = try XCTUnwrap(manifest)
            XCTAssertEqual(saved.retention.audioDeletedAt != nil, shouldDelete, policy.rawValue)
            let reloaded = try await library.store.load(id: session.id)
            let restored = try XCTUnwrap(reloaded)
            XCTAssertEqual(restored.retention.audioDeletedAt, saved.retention.audioDeletedAt, policy.rawValue)
            await library.coordinator.shutdownForTermination()
        }
    }

    func testNeverKeepsAndAfterTranscriptionExpiresLegacyAndRetriedAudio() async throws {
        let library = try await self.library(meetings: 2, startedAgo: 90 * 86_400)
        let end = Date(timeIntervalSince1970: 1_700_000_000)
        for (index, original) in library.meetings.enumerated() {
            var session = original
            session.title = "Same title"
            session.startedAt = end.addingTimeInterval(-60)
            session.endedAt = end
            session.updatedAt = end
            if index == 0 {
                session.transcriptIsComplete = nil
            } else {
                session.events = [.init(id: UUID(), occurredAt: end, kind: .transcriptCoverageIncomplete, trackID: nil, detail: "Before successful retry")]
                session.transcriptIsComplete = true
            }
            try await library.store.save(session)
        }
        library.settings.meetingAudioRetentionPolicy = .never
        await library.coordinator.sweepExpiredAudio()
        for session in library.meetings {
            let kept = try await library.store.loadTranscript(id: session.id)
            XCTAssertTrue(kept?.hasFinalizedAudio == true)
            XCTAssertNil(kept?.retention.audioDeletedAt)
        }
        XCTAssertEqual(library.files.removals, 0)
        library.settings.meetingAudioRetentionPolicy = .afterTranscription
        await library.coordinator.sweepExpiredAudio()
        for session in library.meetings {
            let expired = try await library.store.loadTranscript(id: session.id)
            XCTAssertNotNil(expired?.retention.audioDeletedAt)
            XCTAssertFalse(try XCTUnwrap(expired).hasFinalizedAudio)
        }
        XCTAssertEqual(library.files.removals, 2)
        await library.coordinator.shutdownForTermination()
    }

    func testExtendingRetentionDuringPrivacyWorkKeepsPreviouslyExpiredAudio() async throws {
        for replacement in [MeetingAudioRetentionPolicy.never, .days30] {
            let redactor = SweepRedactor()
            let library = try await self.library(meetings: 1, startedAgo: 10 * 86_400, redactor: redactor)
            let session = library.meetings[0]
            let file = library.directory.appendingPathComponent(session.id.uuidString).appendingPathComponent(Self.audioPath)
            library.settings.meetingAudioRetentionPolicy = .days7
            redactor.duringRedaction = { [settings = library.settings] in
                settings.meetingAudioRetentionPolicy = replacement
            }

            await library.coordinator.sweepExpiredAudio()

            XCTAssertEqual(redactor.calls, 1, "The setting changed after the first deadline check")
            let current = try await library.store.loadTranscript(id: session.id)
            XCTAssertTrue(current?.hasFinalizedAudio == true)
            XCTAssertNil(current?.retention.audioDeletedAt)
            XCTAssertEqual(try Data(contentsOf: file), Self.audio)
            XCTAssertEqual(library.coordinator.retentionSweepRevision, 0)
            XCTAssertEqual(library.coordinator.hasScheduledRetentionSweep, replacement == .days30)

            // The ordinary explicit action still works regardless of the automatic policy.
            let deleted = try await library.coordinator.deleteAudio(sessionID: session.id, expectedOwnership: .guest)
            XCTAssertNotNil(deleted.retention.audioDeletedAt)
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
            await library.coordinator.shutdownForTermination()
        }
    }

    func testSwitchingToAfterTranscriptionDuringRedactionPreservesIncompleteAudio() async throws {
        let redactor = SweepRedactor()
        let library = try await self.library(meetings: 1, startedAgo: 90 * 86_400, redactor: redactor)
        var session = library.meetings[0]
        session.transcriptIsComplete = false
        try await library.store.save(session)
        redactor.duringRedaction = { [settings = library.settings] in
            settings.meetingAudioRetentionPolicy = .afterTranscription
        }

        await library.coordinator.sweepExpiredAudio()

        XCTAssertEqual(redactor.calls, 1)
        let current = try await library.store.loadTranscript(id: session.id)
        XCTAssertTrue(current?.hasFinalizedAudio == true)
        XCTAssertNil(current?.retention.audioDeletedAt)
        XCTAssertEqual(library.coordinator.retentionSweepRevision, 0)
        XCTAssertEqual(library.files.removals, 0)
        await library.coordinator.shutdownForTermination()
    }

    func testCancellationDuringPrivacyWorkCannotCommitEvenIfTheRedactorReturns() async throws {
        let redactor = SweepRedactor()
        let library = try await self.library(meetings: 1, startedAgo: 90 * 86_400, redactor: redactor)
        redactor.duringRedaction = { withUnsafeCurrentTask { $0?.cancel() } }

        await Task { await library.coordinator.sweepExpiredAudio() }.value

        XCTAssertEqual(redactor.calls, 1)
        let current = try await library.store.loadTranscript(id: library.meetings[0].id)
        XCTAssertTrue(current?.hasFinalizedAudio == true)
        XCTAssertNil(current?.retention.audioDeletedAt)
        XCTAssertEqual(library.coordinator.retentionSweepRevision, 0)
        XCTAssertEqual(library.files.removals, 0)
        await library.coordinator.shutdownForTermination()
    }

    func testSweepNeverOverwritesAReplacementManifestEvenAtTheSameTimestamp() async throws {
        let redactor = SweepRedactor()
        let library = try await self.library(meetings: 1, startedAgo: 90 * 86_400, redactor: redactor)
        let session = library.meetings[0]
        let file = library.directory.appendingPathComponent(session.id.uuidString).appendingPathComponent(Self.audioPath)
        redactor.duringRedaction = { [store = library.store] in
            var changed = session
            changed.title = "Changed during privacy admission"
            try await store.save(changed)
        }

        await library.coordinator.sweepExpiredAudio()

        XCTAssertEqual(redactor.calls, 1)
        let current = try await library.store.loadTranscript(id: session.id)
        XCTAssertEqual(current?.updatedAt, session.updatedAt)
        XCTAssertEqual(current?.title, "Changed during privacy admission")
        XCTAssertNil(current?.retention.audioDeletedAt)
        XCTAssertEqual(try Data(contentsOf: file), Self.audio)
        XCTAssertEqual(library.coordinator.retentionSweepRevision, 0)
        XCTAssertTrue(library.coordinator.hasScheduledRetentionSweep)

        // A fresh pass admits that version and retains the updated title.
        await library.coordinator.sweepExpiredAudio()
        let expired = try await library.store.loadTranscript(id: session.id)
        XCTAssertEqual(expired?.title, current?.title)
        XCTAssertNotNil(expired?.retention.audioDeletedAt)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(library.coordinator.retentionSweepRevision, 1)
        await library.coordinator.shutdownForTermination()
    }

    @MainActor
    private final class SweepRedactor: TranscriptTextRedacting {
        var duringRedaction: (@MainActor () async throws -> Void)?
        private(set) var calls = 0

        @MainActor func redactWithSpans(_ text: String) async throws -> TranscriptTextRedaction {
            self.calls += 1
            let action = self.duringRedaction
            self.duringRedaction = nil
            try await action?()
            return .init(text: text, spans: [])
        }
    }

    func testRetryOwnsItsAudioDuringAdmissionEvenBeforeItBecomesActive() async throws {
        let arbiter = StubArbiter()
        let library = try await self.library(meetings: 1, startedAgo: 90 * 86_400, arbiter: arbiter)
        let session = library.meetings[0]
        let url = library.directory.appendingPathComponent(session.id.uuidString).appendingPathComponent(Self.audioPath)
        let coordinator = library.coordinator
        var requests = 0
        arbiter.beforeAdmission = { [weak coordinator] in
            let active = try XCTUnwrap(coordinator)
            requests += 1
            XCTAssertTrue(active.isPipelineSession(session.id))
            XCTAssertNil(active.activeSession)
            await active.sweepExpiredAudio()
            XCTAssertEqual(active.retentionSweepRevision, 0)
            XCTAssertTrue(active.hasScheduledRetentionSweep)
            let held = try await library.store.loadTranscript(id: session.id)
            XCTAssertTrue(held?.hasFinalizedAudio == true)
            XCTAssertNil(held?.retention.audioDeletedAt)
            XCTAssertEqual(try Data(contentsOf: url), Self.audio)
            throw CancellationError()
        }
        defer { arbiter.beforeAdmission = nil }
        do {
            _ = try await coordinator.retryProcessing(sessionID: session.id)
            XCTFail("The arbiter refused the retry")
        } catch is CancellationError {}
        XCTAssertEqual(requests, 1)
        XCTAssertFalse(coordinator.isPipelineSession(session.id))
        await coordinator.sweepExpiredAudio()
        XCTAssertEqual(coordinator.retentionSweepRevision, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        await coordinator.shutdownForTermination()
    }

    func testLegacyGapAndIncompleteEventKeepAudioUntilTheirDatedExpiry() async throws {
        let library = try await self.library(meetings: 2, startedAgo: 45 * 86_400)
        library.settings.meetingAudioRetentionPolicy = .afterTranscription
        for (index, original) in library.meetings.enumerated() {
            var session = original
            session.transcriptIsComplete = nil
            if index == 0 {
                session.transcriptCoverageGaps = [.init(trackID: session.audioTracks[0].id, start: 0, end: 0.5, reason: .processingFailed)]
            } else {
                session.events = [.init(
                    id: UUID(),
                    occurredAt: session.startedAt,
                    kind: .transcriptCoverageIncomplete,
                    trackID: nil,
                    detail: "Synthetic gap"
                )]
            }
            XCTAssertTrue(session.hasIncompleteTranscriptCoverage)
            try await library.store.save(session)
        }
        await library.coordinator.sweepExpiredAudio()
        for meeting in library.meetings {
            let kept = try await library.store.loadTranscript(id: meeting.id)
            XCTAssertTrue(kept?.hasFinalizedAudio == true)
            XCTAssertNil(kept?.retention.audioDeletedAt)
        }
        XCTAssertEqual(library.files.removals, 0)
        library.settings.meetingAudioRetentionPolicy = .days30
        await library.coordinator.sweepExpiredAudio()
        for meeting in library.meetings {
            let expired = try await library.store.loadTranscript(id: meeting.id)
            XCTAssertNotNil(expired?.retention.audioDeletedAt)
            XCTAssertFalse(try XCTUnwrap(expired).hasFinalizedAudio)
        }
        await library.coordinator.shutdownForTermination()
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

    private func library(
        meetings count: Int, startedAgo: TimeInterval, redactor: SweepRedactor? = nil, arbiter: StubArbiter? = nil
    ) async throws -> Library {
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
            var meeting = try self.finishedMeeting(title: "Synthetic meeting \(index)", in: directory, startedAgo: startedAgo)
            if redactor != nil {
                meeting.piiRedactionEnabled = true
                meeting.events = [.init(id: UUID(), occurredAt: meeting.startedAt, kind: .wake, trackID: nil, detail: "Synthetic")]
            }
            try await store.create(meeting)
            try self.writeAudio(of: meeting, in: directory)
            meetings.append(meeting)
        }
        let coordinator = MeetingSessionCoordinator(
            store: store,
            capture: StubCaptureController(),
            processing: StubProcessingController(),
            audioArbiter: arbiter ?? StubArbiter(),
            settings: settings,
            redactorProvider: { redactor }
        )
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
    var beforeAdmission: (@MainActor () async throws -> Void)?

    func acquireMeetingCapture() async throws -> MeetingAudioActivityLease {
        try await self.beforeAdmission?()
        return MeetingAudioActivityLease(id: UUID())
    }

    func release(_ lease: MeetingAudioActivityLease) async {}
}
