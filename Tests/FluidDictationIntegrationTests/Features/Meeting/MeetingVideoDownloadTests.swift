@preconcurrency import AVFoundation
@testable import FluidVoice_Debug
import XCTest

@MainActor
final class MeetingVideoDownloadTests: XCTestCase {
    private var root: URL!
    private var target: URL!
    private var directory: URL!
    private var store: MeetingSessionStore!
    private var session: MeetingSession!

    override func setUp() async throws {
        try await super.setUp()
        self.root = PichiMeetingUIFixtures.temporaryDirectory("MeetingVideoDownloadTests")
        self.target = self.root.appendingPathComponent("Downloads")
        try FileManager.default.createDirectory(at: self.target, withIntermediateDirectories: false)
        self.store = MeetingSessionStore(rootDirectory: self.root.appendingPathComponent("Meetings"))
        self.session = try await MeetingWholeRecordingTests.recording(in: self.store)
        self.directory = try await self.store.sessionDirectory(for: self.session.id)
    }

    override func tearDown() async throws {
        if let root { try FileManager.default.removeItem(at: root) }
        try await super.tearDown()
    }

    private func download() async throws -> URL {
        try await MeetingScreenHistory.download(self.session, into: self.target, profile: PrivateProfileStorage.current, store: self.store)
    }

    private func originals() throws -> [String: Data] {
        let tracks = self.directory.appendingPathComponent("tracks")
        let files = try FileManager.default.subpathsOfDirectory(atPath: tracks.path).filter {
            try tracks.appendingPathComponent($0).resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
        }
        return try Dictionary(uniqueKeysWithValues: files.map { ($0, try Data(contentsOf: tracks.appendingPathComponent($0))) })
    }

    private func downloads() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: self.target.path)
    }

    private func assertRefused(
        _ message: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        check: (any Error) -> Void = { _ in },
        copyItem: @escaping @Sendable (URL, URL) throws -> Void = { try FileManager.default.copyItem(at: $0, to: $1) }
    ) async throws {
        let before = try self.originals()
        do {
            _ = try await MeetingScreenHistory.download(
                self.session,
                into: self.target,
                profile: PrivateProfileStorage.current,
                store: self.store,
                copyItem: copyItem
            )
            XCTFail("Downloaded: \(message)", file: file, line: line)
        } catch { check(error) }
        XCTAssertEqual(try self.downloads(), [], message, file: file, line: line)
        XCTAssertEqual(try self.originals(), before, message, file: file, line: line)
        XCTAssertFalse(MeetingAudioReading.isActive(self.session.id), message, file: file, line: line)
    }

    private func assertPictures(
        _ expected: [(second: Double, picture: Int)],
        in movie: URL,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let asset = AVURLAsset(url: movie)
        for (second, picture) in expected {
            let brightness = try await MeetingVideoFixture.brightness(of: asset, at: second)
            XCTAssertEqual(brightness, MeetingVideoFixture.brightness(picture), accuracy: 14, "\(second)", file: file, line: line)
        }
    }

    private func assertOneFileWithPictureAndWholeSound(
        _ movie: URL,
        lasting seconds: Double = 13,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        XCTAssertEqual(try self.downloads(), [movie.lastPathComponent], file: file, line: line)
        XCTAssertEqual(movie.pathExtension, "mp4", file: file, line: line)
        let asset = AVURLAsset(url: movie)
        let (duration, tracks) = try await asset.load(.duration, .tracks)
        XCTAssertEqual(duration.seconds, seconds, accuracy: 0.1, file: file, line: line)
        XCTAssertEqual(tracks.count, 2, file: file, line: line)
        XCTAssertEqual(tracks.filter { $0.mediaType == .video }.count, 1, file: file, line: line)
        let sound = try XCTUnwrap(tracks.first { $0.mediaType == .audio }, file: file, line: line)
        let time = try await sound.load(.timeRange)
        XCTAssertEqual(time.start.seconds, 0, accuracy: 0.01, file: file, line: line)
        XCTAssertGreaterThanOrEqual(time.duration.seconds, 12.9, file: file, line: line)
        XCTAssertLessThanOrEqual(time.duration.seconds, seconds + 0.1, file: file, line: line)
    }

    private func pictureTime(of movie: URL) async throws -> (start: Double, end: Double) {
        let asset = AVURLAsset(url: movie)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let time = try await track.load(.timeRange)
        let output = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        )
        let reader = try AVAssetReader(asset: asset)
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        defer { reader.cancelReading() }
        var start: Double?
        while let frame = output.copyNextSampleBuffer() {
            guard let pixels = CMSampleBufferGetImageBuffer(frame) else { continue }
            CVPixelBufferLockBaseAddress(pixels, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
            let level = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixels)).load(as: UInt8.self)
            let second = CMSampleBufferGetPresentationTimeStamp(frame).seconds
            if level > 20 {
                start = start ?? second
            } else if let start {
                return (start, second)
            }
        }
        XCTAssertEqual(reader.status, .completed)
        return (try XCTUnwrap(start), time.end.seconds)
    }

    private func writeWindowMovie(brightness: Int32) async throws {
        let encoding = MeetingVideoEncoding(size: CGSize(width: 1280, height: 720), quality: .p720)
        let writer = try MeetingWindowMovieWriter(directory: self.directory, origin: .zero, encoding: encoding)
        var frame: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        XCTAssertEqual(CVPixelBufferCreate(nil, 1280, 720, kCVPixelFormatType_32BGRA, attributes, &frame), kCVReturnSuccess)
        let pixels = try XCTUnwrap(frame)
        CVPixelBufferLockBaseAddress(pixels, [])
        memset(try XCTUnwrap(CVPixelBufferGetBaseAddress(pixels)), brightness, CVPixelBufferGetDataSize(pixels))
        CVPixelBufferUnlockBaseAddress(pixels, [])
        try writer.append(pixels, at: CMTime(value: 1, timescale: 1))
        try writer.append(pixels, at: CMTime(value: 2, timescale: 1))
        let status = await writer.finish(at: CMTime(value: 3, timescale: 1), reason: .completed)
        XCTAssertEqual(status, .completed)
    }

    func testCallVideoAndSoundBecomeOneFileWithThePictureInItsPlace() async throws {
        try await MeetingVideoFixture.write(in: self.directory, hostSeconds: 3)
        let before = try self.originals()
        let movie = try await self.download()
        try await self.assertOneFileWithPictureAndWholeSound(movie)
        let picture = try await self.pictureTime(of: movie)
        XCTAssertEqual(picture.start, 3, accuracy: 0.05)
        try await self.assertPictures([(3.5, 0), (4.5, 1), (5.5, 2), (6.5, 3)], in: movie)
        XCTAssertEqual(try self.originals(), before)
        XCTAssertFalse(MeetingAudioReading.isActive(self.session.id))
    }

    func testPicturesFromBeforeTheSoundAreCutAndTheRestStayInTheirPlace() async throws {
        try await MeetingVideoFixture.write(in: self.directory, hostSeconds: -1.5, pictures: [0, 1, 2, 3, 5], length: 6)
        try MeetingVideoFixture.writeTimeline(
            #"{"version":1,"timescale":2,"origin":-3,"events":[{"at":5,"kind":"end"}]}"#,
            in: self.directory
        )
        let movie = try await self.download()
        try await self.assertOneFileWithPictureAndWholeSound(movie)
        let picture = try await self.pictureTime(of: movie)
        XCTAssertEqual(picture.start, 0, accuracy: 0.05)
        XCTAssertEqual(picture.end, 2.5, accuracy: 0.2)
        try await self.assertPictures([(0.25, 1), (1, 2), (2, 3)], in: movie)
    }

    func testPicturesFromAfterTheSoundAreKeptWithTheWholeSound() async throws {
        try await MeetingVideoFixture.write(in: self.directory, hostSeconds: 11)
        let before = try self.originals()
        let movie = try await self.download()
        try await self.assertOneFileWithPictureAndWholeSound(movie, lasting: 15)
        let picture = try await self.pictureTime(of: movie)
        XCTAssertEqual(picture.start, 11, accuracy: 0.05)
        XCTAssertEqual(picture.end, 15, accuracy: 0.05)
        try await self.assertPictures([(11.5, 0), (12.5, 1), (13.5, 2), (14.5, 3)], in: movie)
        XCTAssertEqual(try self.originals(), before)
    }

    func testVideoThatEndedBeforeTheSoundIsNotDownloaded() async throws {
        try await MeetingVideoFixture.write(in: self.directory, hostSeconds: -5)
        try await self.assertRefused("no picture during the sound", check: { XCTAssertEqual($0 as? RecordingShare.Failure, .invalid) })
    }

    func testVideoThatWasNeverClosedIsDownloadedAndLeftAsItIs() async throws {
        try await MeetingVideoFixture.write(in: self.directory, hostSeconds: 2, isClosed: false)
        let before = try self.originals()
        let movie = try await self.download()
        try await self.assertOneFileWithPictureAndWholeSound(movie)
        try await self.assertPictures([(2.5, 0), (3.5, 1), (4.5, 2), (5.5, 3)], in: movie)
        XCTAssertEqual(try self.originals(), before)
    }

    func testLastPictureStaysInTheDownloadWhileOnlyTheVideoWasInterrupted() async throws {
        for (isClosed, hasIndex) in [(true, false), (false, false), (false, true)] {
            try await MeetingVideoFixture.write(
                in: self.directory,
                hostSeconds: 2,
                pictures: [0, 1, 6],
                pauses: [2, 6.5],
                length: 7,
                isClosed: isClosed,
                hasIndex: hasIndex
            )
            let before = try self.originals()
            let movie = try await self.download()
            try await self.assertOneFileWithPictureAndWholeSound(movie)
            let picture = try await self.pictureTime(of: movie)
            XCTAssertEqual(picture.start, 2, accuracy: 0.05)
            XCTAssertEqual(picture.end, isClosed ? 9 : 13, accuracy: 0.05, "closed: \(isClosed), index: \(hasIndex)")
            try await self.assertPictures([(2.5, 0), (3.5, 1), (5, 1), (7.8, 1), (8.5, 2)], in: movie)
            XCTAssertEqual(try self.originals(), before)
            try FileManager.default.removeItem(at: movie)
        }
    }

    func testStillWindowStaysInTheDownloadUntilTheVideoEnds() async throws {
        try await MeetingVideoFixture.write(in: self.directory, hostSeconds: 2, pictures: [0, 1, 1.2], length: 9)
        let movie = try await self.download()
        try await self.assertOneFileWithPictureAndWholeSound(movie)
        let picture = try await self.pictureTime(of: movie)
        XCTAssertEqual(picture.start, 2, accuracy: 0.05)
        XCTAssertEqual(picture.end, 11, accuracy: 0.05)
        try await self.assertPictures([(2.5, 0), (3.5, 2), (7, 2), (10.7, 2)], in: movie)
        let tracks = try await AVURLAsset(url: movie).loadTracks(withMediaType: .video)
        let (size, transform) = try await XCTUnwrap(tracks.first).load(.naturalSize, .preferredTransform)
        XCTAssertEqual(size, CGSize(width: 320, height: 192))
        XCTAssertTrue(transform.isIdentity)
    }

    func testDamagedCallVideoLeavesNoFile() async throws {
        try await MeetingVideoFixture.write(in: self.directory, hostSeconds: 1)
        try MeetingVideoFixture.writeTimeline("not json", in: self.directory)
        try await self.assertRefused("unreadable times", check: { XCTAssertEqual(($0 as? CocoaError)?.code, .fileReadCorruptFile) })

        try Data("not a movie".utf8).write(to: MeetingVideoPlaybackSource.callVideo(in: self.directory))
        try MeetingVideoFixture.writeTimeline(
            #"{"version":1,"timescale":1,"origin":1,"events":[{"at":5,"kind":"end"}]}"#,
            in: self.directory
        )
        try await self.assertRefused("unreadable video")
        try MeetingVideoFixture.writeTimeline(#"{"version":1,"timescale":1,"origin":1,"events":[]}"#, in: self.directory)
        try await self.assertRefused("unreadable video that was never closed")
    }

    func testWindowMovieIsDownloadedInsteadOfTheCallVideoUnlessItsTimesAreUnusable() async throws {
        try await self.writeWindowMovie(brightness: 220)
        try await MeetingVideoFixture.write(in: self.directory, hostSeconds: 1)
        let window = try await self.download()
        try await self.assertOneFileWithPictureAndWholeSound(window)
        let picture = try await self.pictureTime(of: window)
        XCTAssertEqual(picture.start, 1, accuracy: 0.05)
        let brightness = try await MeetingVideoFixture.brightness(of: AVURLAsset(url: window), at: 1.5)
        XCTAssertEqual(brightness, 220, accuracy: 14)
        try FileManager.default.removeItem(at: window)

        try Data("not json".utf8).write(to: MeetingWindowMovie.index(in: self.directory))
        let call = try await self.download()
        try await self.assertOneFileWithPictureAndWholeSound(call)
        try await self.assertPictures([(1.5, 0), (4.5, 3)], in: call)
        try FileManager.default.removeItem(at: call)

        try FileManager.default.removeItem(at: MeetingVideoPlaybackSource.callVideo(in: self.directory))
        try await self.assertRefused("window movie without times")
    }

    func testCallVideoIsNotDownloadedWithoutTheSound() async throws {
        var deleted = try XCTUnwrap(self.session)
        for index in deleted.audioTracks.indices { deleted.audioTracks[index].chunks = [] }
        deleted.retention.audioDeletedAt = Date()
        try await self.store.save(deleted)
        try await self.store.deleteAudioFiles(for: deleted.id)
        try await MeetingVideoFixture.write(in: self.directory, hostSeconds: 1)
        try await self.assertRefused("deleted sound", check: { XCTAssertEqual(($0 as? CocoaError)?.code, .fileNoSuchFile) })
    }

    func testFullDiskLeavesNoPartOfTheFileAndTheOriginals() async throws {
        try await MeetingVideoFixture.write(in: self.directory, hostSeconds: 1)
        try await self.assertRefused(
            "full disk",
            check: { XCTAssertEqual(($0 as? CocoaError)?.code, .fileWriteOutOfSpace) },
            copyItem: { source, copy in
                try FileManager.default.copyItem(at: source, to: copy)
                throw CocoaError(.fileWriteOutOfSpace)
            }
        )
    }

    func testCancelledDownloadLeavesNoPartOfTheFileAndTheOriginals() async throws {
        try await MeetingVideoFixture.write(in: self.directory, hostSeconds: 1)
        let before = try self.originals()
        let session = try XCTUnwrap(self.session), store = try XCTUnwrap(self.store), target = try XCTUnwrap(self.target)
        let copied = self.expectation(description: "The sound is copied"), resume = DispatchSemaphore(value: 0)
        let task = Task {
            try await MeetingScreenHistory.download(
                session,
                into: target,
                profile: PrivateProfileStorage.current,
                store: store,
                copyItem: { source, copy in
                    try FileManager.default.copyItem(at: source, to: copy)
                    copied.fulfill()
                    _ = resume.wait(timeout: .now() + 10)
                }
            )
        }
        await self.fulfillment(of: [copied], timeout: 10)
        XCTAssertEqual(try self.downloads().count, 1)
        task.cancel()
        resume.signal()
        do {
            _ = try await task.value
            XCTFail("The cancelled download was published")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(try self.downloads(), [])
        XCTAssertEqual(try self.originals(), before)
        XCTAssertFalse(MeetingAudioReading.isActive(session.id))
    }
}
