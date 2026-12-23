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

    func testLaunchParsesEveryMeetingAndTheIndexOnce() async throws {
        let writer = MeetingSessionStore(rootDirectory: self.directory)
        let meetings = (0..<4).map { self.meeting("Synthetic \($0)", hoursLater: Double($0)) }
        for meeting in meetings { try await writer.create(meeting) }

        let store = MeetingSessionStore(rootDirectory: self.directory)
        let recoverable = try await store.loadRecoverable()
        XCTAssertTrue(recoverable.isEmpty)
        let first = try await store.loadHistory()
        let swept = try await store.loadHistoryForMaintenance()
        let shown = try await store.loadHistory()
        XCTAssertEqual(Set(shown.map(\.id)), Set(meetings.map(\.id)))
        XCTAssertEqual(first, shown)
        XCTAssertEqual(swept, shown)
        let parsed = await store.parsedFilesForTesting
        XCTAssertEqual(parsed.filter { $0 == "index" }.count, 1, "The index is not parsed again for every meeting")
        XCTAssertEqual(parsed.filter { $0 != "index" }.sorted(), meetings.map(\.id.uuidString).sorted())
    }

    func testAChangedFileIsParsedAgainAndADeletedMeetingIsGone() async throws {
        let writer = MeetingSessionStore(rootDirectory: self.directory)
        var changed = self.meeting("Before")
        let kept = self.meeting("Kept")
        try await writer.create(changed)
        try await writer.create(kept)
        let store = MeetingSessionStore(rootDirectory: self.directory)
        _ = try await store.loadHistory()
        let before = await store.parsedFilesForTesting.count

        // Another process, such as the command line tool, replaces one file behind this store.
        changed.title = "Behind"
        try await writer.save(changed)
        let titles = try await store.loadHistory().map(\.title)
        XCTAssertEqual(Set(titles), ["Behind", "Kept"], "The new file is read, not the remembered meeting")
        let parsed = await store.parsedFilesForTesting.dropFirst(before)
        XCTAssertEqual(Array(parsed), [changed.id.uuidString], "The untouched meeting is not parsed again")

        changed.title = "Own save"
        try await store.save(changed)
        let own = try await store.loadTranscript(id: changed.id)
        XCTAssertEqual(own?.title, "Own save")
        try await store.delete(id: changed.id)
        let remaining = try await store.loadHistory().map(\.id)
        XCTAssertEqual(remaining, [kept.id])
    }

    func testADecryptedMeetingIsNeverKept() async throws {
        let cipher = try MeetingRecordingCipher(profileID: MeetingProfileOwnership.guest.profileID, key: Data(repeating: 0x31, count: 32))
        let store = MeetingSessionStore(rootDirectory: self.directory, encryptionCipher: cipher)
        var secret = self.meeting("Encrypted")
        secret.requiresEncryptedPersistence = true
        try await store.create(secret)
        for _ in 0..<2 {
            let history = try await store.loadHistory()
            XCTAssertEqual(history.map(\.id), [secret.id])
        }
        let parsed = await store.parsedFilesForTesting.filter { $0 != "index" }
        XCTAssertEqual(parsed, [secret.id.uuidString, secret.id.uuidString], "Each read opens the encrypted file again")
    }

    /// Meetings of one moment have no order of their own, so a list of them starts an hour apart.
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
