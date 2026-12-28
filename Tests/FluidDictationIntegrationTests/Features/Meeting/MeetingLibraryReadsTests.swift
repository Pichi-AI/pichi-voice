@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Every launch looks for interrupted recordings, sweeps expired audio and shows the history. All
/// three read the whole library, so a long history was parsed three times before the page opened.
final class MeetingLibraryReadsTests: XCTestCase {
    private var directory = URL(fileURLWithPath: "/")

    override func setUp() async throws {
        self.directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeetingLibraryReadsTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: self.directory)
    }

    @MainActor
    func testSameStartTimeKeepsTheSameOrderAcrossSavesAndReopening() async throws {
        let writer = MeetingSessionStore(rootDirectory: self.directory)
        let snapshot = MeetingHistorySnapshot(store: writer)
        let tied = (0..<8).map { self.meeting("Synthetic \($0)") }.sorted { $0.id.uuidString < $1.id.uuidString }
        let newest = self.meeting("Newer", hoursLater: 1), oldest = self.meeting("Earlier", hoursLater: -1)
        let expected = ([newest] + tied + [oldest]).map(\.id)
        for meeting in [oldest] + Array(tied.reversed()) + [newest] {
            try await writer.create(meeting)
            snapshot.applyCommitted(meeting)
        }
        XCTAssertEqual(snapshot.sessions.map(\.id), expected)
        await snapshot.refresh()
        XCTAssertEqual(snapshot.sessions.map(\.id), expected)
        let reopened = MeetingSessionStore(rootDirectory: self.directory)
        let full = try await reopened.loadHistory(), list = try await reopened.loadHistoryList()
        XCTAssertEqual(full.map(\.id), expected)
        XCTAssertEqual(list.map(\.id), expected)
    }

    @MainActor
    func testEqualStartsUseTheSameOrderWhenTheAccountAlsoShowsGuestRecordings() async throws {
        let previous = PrivateProfileStorage.current
        defer { PrivateProfileStorage.select(previous) }
        let guest = try PrivateProfileStorage.proposed(context: nil, generation: UUID(), legacyRootDirectory: self.directory)
        let account = try PrivateProfileStorage.proposed(
            context: .init(
                identity: .init(issuer: "https://identity.invalid/history", subject: "test", internalUserID: "test"),
                organizationID: "organization",
                workspaceID: "workspace",
                generation: UUID()
            ),
            generation: UUID(),
            legacyRootDirectory: self.directory
        )
        var first = self.meeting("Guest"), second = self.meeting("Account")
        first.id = try XCTUnwrap(UUID(uuidString: "00000000-0000-4000-8000-000000000001"))
        second.id = try XCTUnwrap(UUID(uuidString: "00000000-0000-4000-8000-000000000002"))
        second.profileOwnership = .init(profile: account)
        try await MeetingSessionStore(rootDirectory: guest.directory("Meetings")).create(first)
        try await MeetingSessionStore(rootDirectory: account.directory("Meetings")).create(second)
        PrivateProfileStorage.select(account)
        let facade = PrivateProfileMeetingStore()
        let visible = try await facade.loadHistoryList()
        await facade.finishProfileTransition()
        XCTAssertEqual(visible.map(\.id), [first.id, second.id])
        XCTAssertEqual(visible.map(\.profileOwnership), [.guest, second.profileOwnership])
    }

    func testLaunchParsesEveryMeetingAndTheIndexOnce() async throws {
        let writer = MeetingSessionStore(rootDirectory: self.directory)
        let meetings = (0..<4).map { self.meeting("Synthetic \($0)", hoursLater: Double($0)) }
        for meeting in meetings { try await writer.create(meeting) }

        let store = MeetingSessionStore(rootDirectory: self.directory)
        let recoverable = try await store.loadRecoverable()
        XCTAssertTrue(recoverable.isEmpty)
        let first = try await store.loadHistoryList()
        let swept = try await store.loadHistoryForMaintenance()
        let shown = try await store.loadHistoryList()
        XCTAssertEqual(Set(shown.map(\.id)), Set(meetings.map(\.id)))
        XCTAssertEqual(first, shown)
        XCTAssertEqual(swept, shown)
        let parsed = await store.parsedFilesForTesting
        XCTAssertEqual(parsed.filter { $0 == "index" }.count, 1, "The index is not parsed again for every meeting")
        XCTAssertEqual(parsed.filter { $0 != "index" }.sorted(), meetings.map(\.id.uuidString).sorted())
    }

    /// iPhone and iPad show whole meetings, so their store keeps them as before.
    @MainActor
    func testAStoreThatKeepsTranscriptsParsesEveryMeetingOnceForWholeReads() async throws {
        let writer = MeetingSessionStore(rootDirectory: self.directory)
        let meetings = (0..<3).map { PichiMeetingUIFixtures.withTranscript(self.meeting("Synthetic \($0)", hoursLater: Double($0))) }
        for meeting in meetings { try await writer.create(meeting) }
        let store = MeetingSessionStore(rootDirectory: self.directory, keepsTranscripts: true)
        _ = try await store.loadRecoverable()
        let first = try await store.loadHistory()
        let swept = try await store.loadHistoryForMaintenance()
        let shown = try await store.loadHistory()
        XCTAssertEqual(first.map(\.transcriptSegments.count), [3, 3, 3])
        XCTAssertEqual(swept, first)
        XCTAssertEqual(shown, first)
        let parsed = await store.parsedFilesForTesting.filter { $0 != "index" }
        XCTAssertEqual(parsed.sorted(), meetings.map(\.id.uuidString).sorted())
        let kept = await store.keptSegmentsForTesting
        XCTAssertEqual(kept, 9)
    }

    func testAChangedFileIsParsedAgainAndADeletedMeetingIsGone() async throws {
        let writer = MeetingSessionStore(rootDirectory: self.directory)
        var changed = self.meeting("Before")
        let kept = self.meeting("Kept")
        try await writer.create(changed)
        try await writer.create(kept)
        let store = MeetingSessionStore(rootDirectory: self.directory)
        _ = try await store.loadHistoryList()
        let before = await store.parsedFilesForTesting.count

        // Another process, such as the command line tool, replaces one file behind this store.
        changed.title = "Behind"
        try await writer.save(changed)
        let titles = try await store.loadHistoryList().map(\.title)
        XCTAssertEqual(Set(titles), ["Behind", "Kept"], "The new file is read, not the remembered meeting")
        let parsed = await store.parsedFilesForTesting.dropFirst(before)
        XCTAssertEqual(Array(parsed), [changed.id.uuidString], "The untouched meeting is not parsed again")

        changed.title = "Own save"
        try await store.save(changed)
        let own = try await store.loadTranscript(id: changed.id)
        XCTAssertEqual(own?.title, "Own save")
        try await store.delete(id: changed.id)
        let remaining = try await store.loadHistoryList().map(\.id)
        XCTAssertEqual(remaining, [kept.id])
    }

    func testADecryptedMeetingIsNeverKept() async throws {
        let cipher = try MeetingRecordingCipher(profileID: MeetingProfileOwnership.guest.profileID, key: Data(repeating: 0x31, count: 32))
        let store = MeetingSessionStore(rootDirectory: self.directory, encryptionCipher: cipher)
        var secret = self.meeting("Encrypted")
        secret.requiresEncryptedPersistence = true
        try await store.create(secret)
        for _ in 0..<2 {
            let history = try await store.loadHistoryList()
            XCTAssertEqual(history.map(\.id), [secret.id])
        }
        let parsed = await store.parsedFilesForTesting.filter { $0 != "index" }
        XCTAssertEqual(parsed, [secret.id.uuidString, secret.id.uuidString], "Each read opens the encrypted file again")
    }

    func testLookingForInterruptedRecordingsLoadsOnlyThoseThatMayResume() async throws {
        let writer = MeetingSessionStore(rootDirectory: self.directory)
        let completed = self.meeting("Completed")
        var interrupted = self.meeting("Interrupted", hoursLater: 1)
        interrupted.state = .interrupted
        var silent = self.failed("Failed without audio", hoursLater: 2)
        var sound = self.failed("Failed with audio", hoursLater: 3)
        silent.audioStorageMode = .retainedFiles
        sound.audioStorageMode = .retainedFiles
        sound.audioTracks[0].chunks = [MeetingAudioChunk(
            id: UUID(), sequence: 0, relativeFilePath: "tracks/microphone/0.m4a",
            presentationStart: .init(value: 0, timescale: 1000), presentationEnd: .init(value: 1000, timescale: 1000),
            discontinuities: [], sha256: "synthetic", byteCount: 1, finalizationState: .finalized
        )]
        for meeting in [completed, interrupted, silent, sound] { try await writer.create(meeting) }
        // A piece of audio counts only while its file is on disk.
        let file = self.directory.appendingPathComponent(sound.id.uuidString).appendingPathComponent("tracks/microphone/0.m4a")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([0]).write(to: file)

        let store = MeetingSessionStore(rootDirectory: self.directory)
        let recoverable = try await store.loadRecoverable()
        XCTAssertEqual(recoverable.map(\.id), [sound.id, interrupted.id])
        let parsed = await store.parsedFilesForTesting.filter { $0 != "index" }
        XCTAssertFalse(parsed.contains(completed.id.uuidString), "A finished recording is not parsed whole")
        XCTAssertEqual(Set(parsed), Set([interrupted, silent, sound].map(\.id.uuidString)))
    }

    func testLookingForInterruptedRecordingsOpensEncryptedOnesWithTheKey() async throws {
        let cipher = try MeetingRecordingCipher(profileID: MeetingProfileOwnership.guest.profileID, key: Data(repeating: 0x31, count: 32))
        let writer = MeetingSessionStore(rootDirectory: self.directory, encryptionCipher: cipher)
        var finished = self.meeting("Encrypted and finished")
        finished.requiresEncryptedPersistence = true
        var interrupted = self.meeting("Encrypted and interrupted", hoursLater: 1)
        interrupted.requiresEncryptedPersistence = true
        interrupted.state = .interrupted
        for meeting in [finished, interrupted] { try await writer.create(meeting) }

        let store = MeetingSessionStore(rootDirectory: self.directory, encryptionCipher: cipher)
        let recoverable = try await store.loadRecoverable()
        XCTAssertEqual(recoverable.map(\.id), [interrupted.id])
        let parsed = await store.parsedFilesForTesting.filter { $0 != "index" }
        XCTAssertEqual(parsed, [interrupted.id.uuidString])

        // Without the key nothing can be read, which is not the same as nothing to recover.
        let locked = MeetingSessionStore(rootDirectory: self.directory)
        do {
            _ = try await locked.loadRecoverable()
            XCTFail("An unreadable history must not look empty")
        } catch MeetingSessionStoreError.historyUnavailable {}
    }

    func testADamagedRecordIsSkippedAndOnlyDamagedRecordsAreAFailure() async throws {
        let writer = MeetingSessionStore(rootDirectory: self.directory)
        var interrupted = self.meeting("Interrupted")
        interrupted.state = .interrupted
        let damaged = self.meeting("Damaged", hoursLater: 1)
        for meeting in [interrupted, damaged] { try await writer.create(meeting) }
        try Data("{ not a record".utf8).write(to: self.directory
            .appendingPathComponent(damaged.id.uuidString).appendingPathComponent("session.json"))

        let first = try await MeetingSessionStore(rootDirectory: self.directory).loadRecoverable()
        XCTAssertEqual(first.map(\.id), [interrupted.id])

        try await writer.delete(id: interrupted.id)
        do {
            _ = try await MeetingSessionStore(rootDirectory: self.directory).loadRecoverable()
            XCTFail("An unreadable history must not look empty")
        } catch MeetingSessionStoreError.historyUnavailable {}
    }

    private func failed(_ title: String, hoursLater: Double) -> MeetingSession {
        var session = self.meeting(title, hoursLater: hoursLater)
        session.state = .failed
        session.failures = [MeetingSessionFailure(id: UUID(), occurredAt: session.startedAt, domain: .capture,
                                                  code: "synthetic", message: "synthetic", recoverable: true)]
        return session
    }

    private func meeting(_ title: String, hoursLater: Double = 0) -> MeetingSession {
        let timebase = MeetingTimebaseMetadata(startedHostTime: 0, machTimebaseNumerator: 1,
                                               machTimebaseDenominator: 1, firstPresentationTime: nil)
        var session = MeetingSession(
            configuration: .init(mode: .inRoom, title: title, microphone: .init(captureDeviceID: "mic-1", displayName: "Mic")),
            startedAt: Date(timeIntervalSince1970: 1_700_000_000 + hoursLater * 3600), timebase: timebase
        )
        session.state = .completed
        session.endedAt = session.startedAt.addingTimeInterval(60)
        session.transcriptTimeDomain = .meetingRelative
        session.audioStorageMode = .memoryOnly
        session.profileOwnership = .guest
        session.audioTracks = [MeetingAudioTrack(id: UUID(), kind: .microphone, sourceIdentifier: "mic-1", sourceDisplayName: "Mic",
                                                 format: nil, timebase: timebase, health: .waiting, chunks: [])]
        return session
    }
}
