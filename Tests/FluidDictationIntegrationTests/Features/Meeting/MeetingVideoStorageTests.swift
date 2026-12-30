import Darwin
@testable import FluidVoice_Debug
import Foundation
import XCTest

@MainActor
final class MeetingVideoStorageTests: XCTestCase {
    private var root = FileManager.default.temporaryDirectory
    private let suite = "MeetingVideoStorageTests.\(UUID().uuidString)"
    private lazy var profile = PrivateProfileSnapshot(
        id: "guest",
        context: nil,
        generation: UUID(),
        rootDirectory: self.root,
        legacyRootDirectory: self.root,
        isReadable: true
    )
    private lazy var store = MeetingSessionStore(rootDirectory: self.profile.directory("Meetings"))
    private lazy var settings = SettingsStore(defaults: UserDefaults(suiteName: self.suite) ?? UserDefaults(), initializeDesktop: false)
    private var current = true
    private var busy: UUID?
    private static let metadata = Data(#"{"version":1,"status":"completed","startSeconds":0,"endSeconds":60}"#.utf8)
    private static let audio = Data("synthetic sound".utf8)

    override func setUp() async throws {
        try await super.setUp()
        // /var is a link on macOS. Use the physical fixture root, just as the private-profile access tests do.
        let physical = try XCTUnwrap(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(physical) }
        let root = URL(fileURLWithPath: String(cString: physical), isDirectory: true)
            .appendingPathComponent("meeting-video-\(UUID().uuidString)", isDirectory: true)
        self.root = root
        let suite = self.suite
        _ = try XCTUnwrap(UserDefaults(suiteName: suite))
        self.addTeardownBlock {
            UserDefaults.standard.removePersistentDomain(forName: suite)
            if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
        }
    }

    private func storage(
        free: Int64? = 50_000_000_000,
        remove: @escaping (MeetingVideoFiles.Candidate, URL) throws -> Void = MeetingVideoFiles.remove
    ) -> MeetingVideoStorage {
        MeetingVideoStorage(
            store: self.store,
            settings: self.settings,
            isCurrent: { self.current && $0 == self.profile },
            canRemove: { self.busy != $0 },
            available: { _ in free },
            remove: remove
        )
    }

    private struct Recording {
        let session: MeetingSession
        let directory: URL
        var id: UUID { self.session.id }
        var tracks: URL { self.directory.appendingPathComponent("tracks", isDirectory: true) }
        var movie: URL { self.tracks.appendingPathComponent("window.mov") }
        var json: URL { self.tracks.appendingPathComponent("window.json") }
        var audio: URL { self.tracks.appendingPathComponent("recording.mp4") }
    }

    private func recording(days: Int = 10, bytes: Int = 21, change: (inout MeetingSession) -> Void = { _ in }) async throws -> Recording {
        let end = Date(timeIntervalSinceNow: Double(-days * 86_400))
        let configuration = MeetingCaptureConfiguration(
            mode: .onlineCall,
            title: "Synthetic",
            application: MeetingApplicationIdentity(bundleIdentifier: "test.synthetic", displayName: "Synthetic"),
            microphone: MeetingMicrophoneIdentity(captureDeviceID: "synthetic", displayName: "Synthetic")
        )
        var session = MeetingSession(
            configuration: configuration,
            startedAt: end.addingTimeInterval(-60),
            timebase: .init(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil)
        )
        session.profileOwnership = .guest
        session.state = .completed
        session.endedAt = end
        session.transcriptIsComplete = true
        session.audioTracks = [MeetingAudioTrackKind.applicationAudio, .microphone].map { kind in
            MeetingAudioTrack(
                id: UUID(),
                kind: kind,
                sourceIdentifier: kind.rawValue,
                sourceDisplayName: "Synthetic",
                format: nil,
                timebase: session.timebase,
                health: .waiting,
                chunks: []
            )
        }
        session.transcriptSegments = [MeetingTranscriptSegment(
            id: UUID(),
            start: .init(value: 0, timescale: 1),
            end: .init(value: 1, timescale: 1),
            sourceTrackID: session.audioTracks[0].id,
            speakerID: nil,
            text: "preserved",
            revision: 0,
            status: .final,
            overlap: .none,
            completeness: .complete
        )]
        change(&session)
        try await self.store.create(session)
        let value = Recording(session: session, directory: try await self.store.sessionDirectory(for: session.id))
        try FileManager.default.createDirectory(at: value.tracks, withIntermediateDirectories: true)
        try Data(repeating: 4, count: bytes).write(to: value.movie)
        try Self.metadata.write(to: value.json)
        try Self.audio.write(to: value.audio)
        return value
    }

    func testBudgetReservesSoundAndWarnsBeforeRefusal() {
        let floor = MeetingPCMStoragePolicy.requiredFreeBytes(trackCount: 2)
        func status(_ bytes: Int64, free: Int64? = 10_000_000_000) -> MeetingVideoBudget.Status {
            MeetingVideoBudget(used: bytes, free: free).status(limitGB: 1)
        }
        XCTAssertEqual(status(899_999_999), .ready)
        XCTAssertNil(MeetingVideoStorageSettings.warning(.ready))
        XCTAssertEqual(status(900_000_000), .nearLimit)
        XCTAssertNotNil(MeetingVideoStorageSettings.warning(.nearLimit))
        XCTAssertTrue(status(900_000_000).allowsVideo)
        XCTAssertEqual(status(1_000_000_000), .limitReached)
        XCTAssertFalse(status(Int64.max).allowsVideo)
        XCTAssertEqual(status(0, free: nil), .unavailable)
        XCTAssertEqual(status(0, free: floor), .lowDiskSpace)
        XCTAssertEqual(status(0, free: floor + MeetingVideoBudget.headroom), .nearLimit)
        XCTAssertFalse(MeetingVideoBudget(used: 0, free: Int64.max).status(limitGB: Int.max).allowsVideo)
    }

    func testRestartUsesProfilePreferencesAndCountsIncompleteVideoDuringCapture() async throws {
        XCTAssertEqual(self.settings.meetingVideoCountdownSeconds, 3)
        self.settings.meetingVideoCountdownSeconds = 0
        XCTAssertEqual(self.settings.meetingVideoCountdownSeconds, 0)
        self.settings.meetingVideoCountdownSeconds = 5
        self.settings.meetingVideoCountdownSeconds = -1
        XCTAssertEqual(self.settings.meetingVideoQuality, .p720)
        XCTAssertEqual(self.settings.meetingVideoLimitGB, 10)
        self.settings.meetingVideoQuality = .p1080
        self.settings.meetingVideoLimitGB = 1
        self.settings.meetingVideoLimitGB = -1
        let reopened = SettingsStore(defaults: try XCTUnwrap(UserDefaults(suiteName: self.suite)), initializeDesktop: false)
        XCTAssertEqual(reopened.meetingVideoCountdownSeconds, 5)
        XCTAssertEqual(reopened.meetingVideoQuality, .p1080)
        XCTAssertEqual(reopened.meetingVideoQuality.bitRate, 400_000)
        XCTAssertEqual(MeetingVideoQuality.p720.bitRate, 170_000)
        XCTAssertEqual(reopened.meetingVideoLimitGB, 1)
        let active = try await self.recording { $0.state = .recording; $0.endedAt = nil }
        try FileManager.default.removeItem(at: active.json)
        let service = self.storage()
        let status = await service.check(session: active.session, directory: active.directory, profile: self.profile)
        XCTAssertEqual(status, .ready)
        let handle = try FileHandle(forWritingTo: active.movie)
        try handle.truncate(atOffset: 1_000_000_000)
        try handle.close()
        let full = await service.check(session: active.session, directory: active.directory, profile: self.profile)
        XCTAssertEqual(full, .limitReached)
        let restarted = self.storage()
        let budget = try await restarted.budget(profile: self.profile)
        XCTAssertEqual(budget.used, 1_000_000_000)
        let candidates = try await restarted.review(profile: self.profile)
        XCTAssertTrue(candidates.isEmpty)
        XCTAssertEqual(try Data(contentsOf: active.audio), Self.audio)
        let saved = try await self.store.loadTranscript(id: active.id)
        XCTAssertEqual(saved?.transcriptSegments.first?.text, "preserved")
    }

    func testDiskUnavailablePrivacyAndStaleProfileNeverAdmitVideo() async throws {
        let item = try await self.recording()
        for free in [Int64(0), nil] {
            let status = await self.storage(free: free).check(session: item.session, directory: item.directory, profile: self.profile)
            XCTAssertEqual(status, free == nil ? .unavailable : .lowDiskSpace)
        }
        let service = self.storage()
        for change: (inout MeetingSession) -> Void in [
            { $0.audioStorageMode = .memoryOnly }, { $0.requiresEncryptedPersistence = true },
            { $0.profileOwnership = nil }, { $0.maskSavedVoices = true }, { $0.piiRedactionEnabled = true }
        ] {
            var session = item.session
            change(&session)
            let result = await service.check(session: session, directory: item.directory, profile: self.profile)
            XCTAssertEqual(result, .restricted)
        }
        let wrong = await service.check(session: item.session, directory: self.root, profile: self.profile)
        XCTAssertEqual(wrong, .restricted)
        self.current = false
        let concealed = await service.check(session: item.session, directory: item.directory, profile: self.profile)
        XCTAssertEqual(concealed, .restricted)
        XCTAssertEqual(try Data(contentsOf: item.audio), Self.audio)
    }

    func testReviewCancelThenConfirmOnlyChosenOldMovieThroughSettings() async throws {
        let old = try await self.recording(days: 30, bytes: 40)
        let other = try await self.recording(days: 8, bytes: 20)
        _ = try await self.recording(days: 1, bytes: 10)
        let model = MeetingVideoStorageModel(storage: self.storage(), profile: self.profile)
        await model.run()
        XCTAssertEqual(model.budget?.used, 70)
        model.review()
        await model.run()
        XCTAssertEqual(model.candidates.map(\.id), [old.id, other.id])
        XCTAssertTrue(model.selection.isEmpty)
        model.selection = [old.id]
        model.preview()
        XCTAssertEqual(model.confirmation.map(\.id), [old.id])
        model.confirmation = []
        await model.run()
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.movie.path))
        model.preview()
        model.confirm(model.confirmation)
        await model.run()
        XCTAssertEqual(model.budget?.used, 30)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.movie.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.json.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.movie.path))
        XCTAssertEqual(try Data(contentsOf: old.audio), Self.audio)
        let saved = try await self.store.loadTranscript(id: old.id)
        XCTAssertEqual(saved?.transcriptSegments.first?.text, "preserved")
        XCTAssertTrue(model.confirmation.isEmpty)
        XCTAssertTrue(model.selection.isEmpty)
    }

    func testAudioRetentionPreservesWindowFilesIncludingUnfinishedMovies() async throws {
        let item = try await self.recording()
        try await self.store.deleteAudioFiles(for: item.id, expectedOwnership: .guest)
        XCTAssertFalse(FileManager.default.fileExists(atPath: item.audio.path))
        XCTAssertEqual(try Data(contentsOf: item.json), Self.metadata)
        try FileManager.default.removeItem(at: item.json)
        try await self.store.deleteAudioFiles(for: item.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: item.movie.path))
    }

    func testExcludeIncompleteProtectedForeignBusyAndUnrecognizedRecordings() async throws {
        let only = try await self.recording()
        let busy = try await self.recording()
        self.busy = busy.id
        let playing = try await self.recording()
        let reading = MeetingAudioReading(playing.id)
        defer { withExtendedLifetime(reading) {} }
        _ = try await self.recording { $0.state = .interrupted }
        _ = try await self.recording { $0.state = .recording }
        _ = try await self.recording { $0.endedAt = nil }
        _ = try await self.recording { $0.transcriptIsComplete = false }
        _ = try await self.recording { $0.maskSavedVoices = true }
        _ = try await self.recording { $0.audioStorageMode = .memoryOnly }
        _ = try await self.recording {
            $0.profileOwnership = MeetingProfileOwnership(
                profileID: "other",
                issuer: nil,
                subject: nil,
                internalUserID: nil,
                organizationID: nil,
                workspaceID: nil
            )
        }
        for value in [
            "{}",
            "unreadable",
            #"{"version":1,"status":"recording","startSeconds":0,"endSeconds":60}"#,
            #"{"version":1,"status":"completed","isProtected":true,"startSeconds":0,"endSeconds":60}"#,
            #"{"version":1,"status":"completed","startSeconds":4,"endSeconds":1}"#,
            #"{"version":2,"status":"completed","startSeconds":0,"endSeconds":60}"#
        ] {
            let item = try await self.recording()
            try Data(value.utf8).write(to: item.json)
        }
        let oversized = try await self.recording()
        try (Self.metadata + Data(repeating: 32, count: 4096)).write(to: oversized.json)
        let empty = try await self.recording(bytes: 0)
        let candidates = try await self.storage().review(profile: self.profile)
        XCTAssertEqual(candidates.map(\.id), [only.id])
        XCTAssertTrue(FileManager.default.fileExists(atPath: empty.movie.path))
        var protected = only.session
        protected.requiresEncryptedPersistence = true
        let protectedReview = try await MeetingVideoFiles.candidates(sessions: [protected], profile: self.profile)
        XCTAssertTrue(protectedReview.isEmpty)
    }

    func testConfirmationCannotRemoveReplacedMovieNewReaderOrChangedMeeting() async throws {
        let service = self.storage()
        let replaced = try await self.recording()
        let playing = try await self.recording()
        let changed = try await self.recording()
        let preview = try await service.review(profile: self.profile)
        XCTAssertEqual(preview.count, 3)
        let replacement = Data(repeating: 7, count: 21)
        try replacement.write(to: replaced.movie, options: .atomic)
        let reading = MeetingAudioReading(playing.id)
        defer { withExtendedLifetime(reading) {} }
        var session = changed.session
        session.state = .processing
        try await self.store.save(session)
        let count = try await service.deleteConfirmed(preview, profile: self.profile)
        XCTAssertEqual(count, 0)
        XCTAssertEqual(try Data(contentsOf: replaced.movie), replacement)
        XCTAssertTrue(FileManager.default.fileExists(atPath: changed.movie.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: playing.movie.path))
    }

    func testLinkedTracksAndMoviesNeverRemoveOtherFiles() async throws {
        let service = self.storage()
        let item = try await self.recording()
        let link = try await self.recording()
        let preview = try await service.review(profile: self.profile)
        let outside = self.root.appendingPathComponent("outside", isDirectory: true)
        let manager = FileManager.default
        try manager.moveItem(at: item.tracks, to: outside)
        try manager.createSymbolicLink(at: item.tracks, withDestinationURL: outside)
        try manager.removeItem(at: link.movie)
        try manager.createSymbolicLink(at: link.movie, withDestinationURL: outside.appendingPathComponent("window.mov"))
        let admitted = await service.check(session: item.session, directory: item.directory, profile: self.profile)
        XCTAssertEqual(admitted, .unavailable)
        let count = try await service.deleteConfirmed(preview, profile: self.profile)
        XCTAssertEqual(count, 0)
        XCTAssertEqual(try Data(contentsOf: outside.appendingPathComponent("recording.mp4")), Self.audio)
        XCTAssertTrue(manager.fileExists(atPath: outside.appendingPathComponent("window.mov").path))
    }

    func testCleanupFailureReportsPartialOutcomeAndRescansActualBytes() async throws {
        let failed = try await self.recording(days: 20, bytes: 31)
        let other = try await self.recording(days: 10, bytes: 29)
        let storage = self.storage { item, root in
            if item.id == failed.id { throw CocoaError(.fileWriteNoPermission) }
            try MeetingVideoFiles.remove(item, root: root)
        }
        let model = MeetingVideoStorageModel(storage: storage, profile: self.profile)
        model.review()
        await model.run()
        model.selection = [failed.id, other.id]
        model.preview()
        model.confirm(model.confirmation)
        await model.run()
        XCTAssertEqual(model.budget?.used, 31)
        XCTAssertEqual(model.message, AppLocalization.text("Some videos could not be deleted or are now in use. Review the list again."))
        XCTAssertTrue(FileManager.default.fileExists(atPath: failed.movie.path))
        XCTAssertEqual(try Data(contentsOf: failed.json), Self.metadata)
        XCTAssertFalse(FileManager.default.fileExists(atPath: other.movie.path))
        XCTAssertEqual(try Data(contentsOf: failed.audio), Self.audio)
        model.review()
        await model.run()
        XCTAssertEqual(model.candidates.map(\.id), [failed.id])
    }

    func testCancellationAndProfileChangeDiscardSelectionWithoutDeletion() async throws {
        let item = try await self.recording()
        let service = self.storage()
        let model = MeetingVideoStorageModel(storage: service, profile: self.profile)
        for cancel in [true, false] {
            model.review()
            await model.run()
            model.selection = [item.id]
            model.preview()
            XCTAssertEqual(model.confirmation.count, 1)
            model.confirm(model.confirmation)
            if cancel {
                let task = Task { @MainActor in await model.run() }
                task.cancel()
                await task.value
            } else {
                self.current = false
                await model.run()
            }
            XCTAssertTrue(model.confirmation.isEmpty)
            XCTAssertTrue(model.candidates.isEmpty)
            XCTAssertNil(model.budget)
            XCTAssertTrue(FileManager.default.fileExists(atPath: item.movie.path))
        }
    }
}
