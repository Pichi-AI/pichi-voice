#if os(macOS)
@preconcurrency import AVFoundation
@testable import FluidVoice_Debug
import XCTest

@MainActor
final class MeetingScreenHistoryTests: XCTestCase {
    private var root: URL!
    private var source: URL!
    private var store: MeetingSessionStore!
    private var session: MeetingSession!
    private var profile: PrivateProfileSnapshot!

    override func setUp() async throws {
        try await super.setUp()
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("tracks"), withIntermediateDirectories: true)
        store = MeetingSessionStore(rootDirectory: root.appendingPathComponent("Meetings"))
        source = MeetingWindowMovie.url(in: root)
        profile = PrivateProfileStorage.current
        let encoding = MeetingVideoEncoding(size: CGSize(width: 1280, height: 720), quality: .p720)
        let writer = try MeetingWindowMovieWriter(directory: root, origin: .zero, encoding: encoding)
        var frame: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        XCTAssertEqual(CVPixelBufferCreate(nil, 1280, 720, kCVPixelFormatType_32BGRA, attributes, &frame), kCVReturnSuccess)
        let pixels = try XCTUnwrap(frame)
        CVPixelBufferLockBaseAddress(pixels, [])
        memset(try XCTUnwrap(CVPixelBufferGetBaseAddress(pixels)), 70, CVPixelBufferGetDataSize(pixels))
        CVPixelBufferUnlockBaseAddress(pixels, [])
        try writer.append(pixels, at: .zero)
        try writer.append(pixels, at: CMTime(value: 1, timescale: 2))
        let status = await writer.finish(at: CMTime(value: 1, timescale: 1), reason: .completed)
        XCTAssertEqual(status, .completed)
        session = try await MeetingScreenHistory.session(movie: source, id: UUID(), startedAt: Date(timeIntervalSince1970: 200), profile: profile)
    }

    override func tearDown() async throws {
        if let root { try FileManager.default.removeItem(at: root) }
        try await super.tearDown()
    }

    func testMovieAppearsInOrdinaryHistoryAfterReopenAndExportsWithoutReplacingFiles() async throws {
        let bytes = try Data(contentsOf: source)
        try await store.createScreenRecording(session, movie: source) { true }
        let reopened = MeetingSessionStore(rootDirectory: root.appendingPathComponent("Meetings"))
        let history = try await reopened.loadHistoryList()
        XCTAssertEqual(history.map(\.id), [session.id])
        let row = try XCTUnwrap(history.first)
        XCTAssertEqual(row.state, .completed)
        XCTAssertEqual(row.isScreenRecording, true)
        XCTAssertEqual(row.duration, 1, accuracy: 0.05)
        XCTAssertTrue(row.audioTracks.isEmpty)
        XCTAssertTrue(row.transcriptSegments.isEmpty)
        XCTAssertFalse(row.offersTranscriptionRetry)
        let first = try await MeetingScreenHistory.download(row, into: root, profile: profile, store: reopened)
        let second = try await MeetingScreenHistory.download(row, into: root, profile: profile, store: reopened)
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(try Data(contentsOf: first), bytes)
        XCTAssertEqual(try Data(contentsOf: second), bytes)
        XCTAssertFalse(MeetingAudioReading.isActive(row.id))
        try await reopened.delete(id: row.id)
        let remaining = try await reopened.loadHistoryList()
        XCTAssertTrue(remaining.isEmpty)
        XCTAssertEqual(try Data(contentsOf: source), bytes)
        XCTAssertEqual(try Data(contentsOf: first), bytes)
    }

    func testMissingFileOrStaleProfileLeavesNoRowAndKeepsTheOriginal() async throws {
        do {
            try await store.createScreenRecording(session, movie: root.appendingPathComponent("missing.mov")) { true }
            XCTFail("Missing recording accepted")
        } catch {}
        do {
            try await store.createScreenRecording(session, movie: source) { false }
            XCTFail("Stale profile accepted")
        } catch {}
        let history = try await store.loadHistoryList()
        XCTAssertTrue(history.isEmpty)
        XCTAssertTrue(MeetingWindowMovie.isRegular(source))
        try await store.createScreenRecording(session, movie: source) { true }
        var wrongOwner = try XCTUnwrap(session)
        wrongOwner.profileOwnership = .init(profileID: "other", issuer: nil, subject: nil, internalUserID: nil, organizationID: nil, workspaceID: nil)
        do {
            _ = try await MeetingScreenHistory.download(wrongOwner, into: root, profile: profile, store: store)
            XCTFail("Wrong profile exported")
        } catch {}
        XCTAssertFalse(MeetingAudioReading.isActive(session.id))
    }

    func testOnlyCompletedLocalScreenMoviesCanOmitTheMeetingTracks() throws {
        var changed = try XCTUnwrap(session)
        changed.isScreenRecording = nil
        XCTAssertThrowsError(try changed.validateForPersistence())
        changed.isScreenRecording = true
        changed.state = .recording
        XCTAssertThrowsError(try changed.validateForPersistence())
        changed.state = .completed
        changed.audioStorageMode = .memoryOnly
        XCTAssertThrowsError(try changed.validateForPersistence())
        changed.audioStorageMode = .retainedFiles
        changed.requiresEncryptedPersistence = true
        XCTAssertThrowsError(try changed.validateForPersistence())
        changed.requiresEncryptedPersistence = nil
        changed.profileOwnership = nil
        XCTAssertThrowsError(try changed.validateForPersistence())
    }

    func testTheProfileStoreAcceptsOnlyAMovieOfTheProfileThatRecordedIt() async throws {
        let original = PrivateProfileStorage.current
        defer { PrivateProfileStorage.select(original) }
        let guest = try PrivateProfileStorage.proposed(
            context: nil, generation: UUID(), legacyRootDirectory: root.appendingPathComponent("Profile")
        )
        PrivateProfileStorage.select(guest)
        let facade = PrivateProfileMeetingStore()
        let movie = try await MeetingScreenHistory.session(movie: source, id: UUID(), startedAt: nil, profile: guest)
        var foreign = movie
        foreign.id = UUID()
        foreign.profileOwnership = .init(profileID: "other", issuer: nil, subject: nil, internalUserID: nil, organizationID: nil, workspaceID: nil)
        do {
            try await facade.createScreenRecording(foreign, movie: source, profile: guest)
            XCTFail("A movie of another profile was saved")
        } catch AccountError.staleOperation {}
        try await facade.createScreenRecording(movie, movie: source, profile: guest)
        let saved = try await MeetingSessionStore(rootDirectory: guest.directory("Meetings")).loadHistoryList()
        XCTAssertEqual(saved.map(\.id), [movie.id])
        XCTAssertTrue(MeetingWindowMovie.isRegular(source))
    }
}
#endif
