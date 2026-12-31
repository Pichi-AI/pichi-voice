@preconcurrency import AVFoundation
@testable import FluidVoice_Debug
import XCTest

@MainActor
final class MeetingVideoDownloadTests: XCTestCase {
    private typealias Status = MeetingWindowMovie.Status
    private static let longestTimeAfterLastWrittenPicture = 1.25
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
            let brightness = try await self.brightness(of: asset, at: second)
            XCTAssertEqual(brightness, self.brightness(picture), accuracy: 14, "\(second)", file: file, line: line)
        }
    }

    private func assertOneFileWithPictureAndWholeSound(
        _ movie: URL,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        XCTAssertEqual(try self.downloads(), [movie.lastPathComponent], file: file, line: line)
        XCTAssertEqual(movie.pathExtension, "mp4", file: file, line: line)
        let asset = AVURLAsset(url: movie)
        let (duration, tracks) = try await asset.load(.duration, .tracks)
        XCTAssertEqual(duration.seconds, 13, accuracy: 0.1, file: file, line: line)
        XCTAssertEqual(tracks.count, 2, file: file, line: line)
        XCTAssertEqual(tracks.filter { $0.mediaType == .video }.count, 1, file: file, line: line)
        let sound = try XCTUnwrap(tracks.first { $0.mediaType == .audio }, file: file, line: line)
        let time = try await sound.load(.timeRange)
        XCTAssertEqual(time.start.seconds, 0, accuracy: 0.01, file: file, line: line)
        XCTAssertGreaterThanOrEqual(time.duration.seconds, 12.9, file: file, line: line)
        XCTAssertLessThanOrEqual(time.duration.seconds, 13.1, file: file, line: line)
    }

    /// The system fills the time after the picture with black or keeps the last picture until the sound ends, and it does
    /// not say which. `end` is where black begins, or nil when the last picture stays. `lastChange` is the last new picture.
    private func pictureTime(of movie: URL) async throws -> (start: Double, end: Double?, lastChange: Double) {
        let asset = AVURLAsset(url: movie)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let output = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        )
        let reader = try AVAssetReader(asset: asset)
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        defer { reader.cancelReading() }
        var start: Double?, lastChange = 0.0, shown = 0
        while let frame = output.copyNextSampleBuffer() {
            guard let pixels = CMSampleBufferGetImageBuffer(frame) else { continue }
            CVPixelBufferLockBaseAddress(pixels, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
            let level = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixels)).load(as: UInt8.self)
            let second = CMSampleBufferGetPresentationTimeStamp(frame).seconds
            if level > 20 {
                start = start ?? second
                if abs(Int(level) - shown) > 14 { (shown, lastChange) = (Int(level), second) }
            } else if let start {
                return (start, second, lastChange)
            }
        }
        XCTAssertEqual(reader.status, .completed)
        return (try XCTUnwrap(start), nil, lastChange)
    }

    private func assertEnd(
        of picture: (start: Double, end: Double?, lastChange: Double),
        at end: Double,
        accuracy: Double,
        _ message: String = "",
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        if let black = picture.end {
            XCTAssertEqual(black, end, accuracy: accuracy, message, file: file, line: line)
        } else {
            XCTAssertLessThan(picture.lastChange, end, "Nothing new after the video ended. \(message)", file: file, line: line)
        }
    }

    private func brightness(_ picture: Int) -> Int { 40 + 30 * picture }

    private func brightness(of asset: AVAsset, at second: Double) async throws -> Int {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let image = try await generator.image(at: self.time(second)).image
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: try XCTUnwrap(image.colorSpace),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return Int(try XCTUnwrap(context.data).load(as: UInt8.self))
    }

    private func time(_ second: Double) -> CMTime { CMTime(value: CMTimeValue((second * 600).rounded()), timescale: 600) }

    private func pixels(_ picture: Int) throws -> CVPixelBuffer {
        var created: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        XCTAssertEqual(CVPixelBufferCreate(nil, 1280, 720, kCVPixelFormatType_32BGRA, attributes, &created), kCVReturnSuccess)
        let pixels = try XCTUnwrap(created)
        CVPixelBufferLockBaseAddress(pixels, [])
        defer { CVPixelBufferUnlockBaseAddress(pixels, []) }
        memset(try XCTUnwrap(CVPixelBufferGetBaseAddress(pixels)), Int32(self.brightness(picture)), CVPixelBufferGetDataSize(pixels))
        return pixels
    }

    private func wait(_ what: String, _ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(60))
        while try await !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out: \(what)")
                throw Status.unavailable
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func startVideo(_ pictures: [(second: Double, picture: Int?)]) async throws -> MeetingWindowMovieWriter {
        for file in [MeetingWindowMovie.url(in: self.directory), MeetingWindowMovie.index(in: self.directory)] {
            try? FileManager.default.removeItem(at: file)
        }
        let writer = try MeetingWindowMovieWriter(
            directory: self.directory,
            origin: .zero,
            encoding: MeetingVideoEncoding(size: CGSize(width: 1280, height: 720), quality: .p720)
        )
        for (second, picture) in pictures {
            let time = self.time(second)
            try writer.append(try picture.map { try self.pixels($0) }, at: time)
            try await self.wait("the picture at \(second)") {
                if Mirror(reflecting: writer).children.first(where: { $0.label == "last" })?.value as? CMTime == time { return true }
                try writer.append(nil, at: time)
                return false
            }
        }
        return writer
    }

    private func writeVideo(_ pictures: [(second: Double, picture: Int?)], until end: Double, reason: Status = .completed) async throws {
        let writer = try await self.startVideo(pictures)
        let status = await writer.finish(at: self.time(end), reason: reason)
        XCTAssertEqual(status, reason)
    }

    private func writeShortVideo() async throws {
        try await self.writeVideo([(1, 0), (2, 1)], until: 3)
    }

    private func writeVideoCutOffByACrash() async throws -> Double {
        let writer = try await self.startVideo((0..<7).map { (Double($0) + 2, $0) })
        let url = MeetingWindowMovie.url(in: self.directory), index = MeetingWindowMovie.index(in: self.directory)
        let marker = try Data(contentsOf: index)
        var movie = Data(), length = 0.0
        try await self.wait("the fragments on the disk") {
            movie = try Data(contentsOf: url)
            let copy = self.root.appendingPathComponent(UUID().uuidString + ".mov")
            try movie.write(to: copy)
            let asset = AVURLAsset(url: copy)
            defer { withExtendedLifetime(asset) {} }
            guard let track = try? await asset.loadTracks(withMediaType: .video).first,
                  let time = try? await track.load(.timeRange), time.duration.isNumeric else { return false }
            length = time.duration.seconds
            return length >= 3
        }
        _ = await writer.finish(at: self.time(9), reason: .completed)
        try movie.write(to: url)
        try marker.write(to: index)
        let saved = try XCTUnwrap(MeetingWindowMovie.read(in: self.directory))
        XCTAssertEqual(saved.status, .recording)
        XCTAssertNil(saved.endSeconds)
        XCTAssertEqual(saved.startSeconds, 2, accuracy: 0.001)
        return length
    }

    private func assertReadablePartIsDownloaded(lasting length: Double, file: StaticString = #filePath, line: UInt = #line) async throws {
        let before = try self.originals()
        let movie = try await self.download()
        try await self.assertOneFileWithPictureAndWholeSound(movie, file: file, line: line)
        let picture = try await self.pictureTime(of: movie), nearEnd = length - 0.2
        XCTAssertEqual(picture.start, 2, accuracy: 0.05, file: file, line: line)
        self.assertEnd(of: picture, at: 2 + length, accuracy: Self.longestTimeAfterLastWrittenPicture, file: file, line: line)
        try await self.assertPictures([(2.5, 0), (3.5, 1), (4.5, 2), (2 + nearEnd, Int(nearEnd))], in: movie, file: file, line: line)
        XCTAssertEqual(try self.originals(), before, file: file, line: line)
        XCTAssertFalse(MeetingAudioReading.isActive(self.session.id), file: file, line: line)
    }

    func testVideoLeftOpenByACrashIsDownloadedWithItsReadablePartAndTheWholeSound() async throws {
        let length = try await self.writeVideoCutOffByACrash()
        try await self.assertReadablePartIsDownloaded(lasting: length)
    }

    func testVideoWhoseWriterFailedIsDownloadedUpToWhereItsFileEnds() async throws {
        let length = try await self.writeVideoCutOffByACrash()
        try MeetingWindowMovie(startSeconds: 2, endSeconds: 2 + length + 2, status: .storage).save(in: self.directory)
        try await self.assertReadablePartIsDownloaded(lasting: length)
    }

    func testVideoIsDownloadedWhateverEndedIt() async throws {
        try await self.writeVideo([(2, 0), (3, 1), (4, 2)], until: 5, reason: .permission)
        let saved = try XCTUnwrap(MeetingWindowMovie.read(in: self.directory))
        for reason in [Status.permission, .limitReached, .paused] {
            try MeetingWindowMovie(startSeconds: saved.startSeconds, endSeconds: saved.endSeconds, status: reason).save(in: self.directory)
            let before = try self.originals()
            let movie: URL
            do {
                movie = try await self.download()
            } catch {
                XCTFail("Not downloaded: \(reason.rawValue), \(error)")
                continue
            }
            try await self.assertOneFileWithPictureAndWholeSound(movie)
            let picture = try await self.pictureTime(of: movie)
            XCTAssertEqual(picture.start, 2, accuracy: 0.05, reason.rawValue)
            self.assertEnd(of: picture, at: 5, accuracy: 0.05, reason.rawValue)
            try await self.assertPictures([(2.5, 0), (3.5, 1), (4.5, 2)], in: movie)
            XCTAssertEqual(try self.originals(), before, reason.rawValue)
            XCTAssertFalse(MeetingAudioReading.isActive(self.session.id), reason.rawValue)
            try FileManager.default.removeItem(at: movie)
        }
    }

    func testStillWindowStaysInTheDownloadUntilTheVideoEnds() async throws {
        typealias Written = [(second: Double, picture: Int?)]
        let stillToTheEnd: Written = [(2, 0), (2.2, 3), (3.2, nil), (4.2, nil), (5.2, nil), (6.2, nil), (7.2, nil), (8.2, nil)]
        let changedNearTheEnd: Written = [(2, 0), (3, nil), (4, nil), (5, nil), (6, nil), (7, nil), (7.6, 1), (7.8, 3)]
        let stills: [(pictures: Written, shown: [(second: Double, picture: Int)])] = [
            (stillToTheEnd, [(2.1, 0), (2.5, 3), (5, 3), (8.1, 3), (8.5, 3)]),
            (changedNearTheEnd, [(2.5, 0), (7.5, 0), (7.7, 1), (7.9, 3)])
        ]
        for (pictures, shown) in stills {
            try await self.writeVideo(pictures, until: 8.9)
            let movie = try await self.download()
            try await self.assertOneFileWithPictureAndWholeSound(movie)
            let picture = try await self.pictureTime(of: movie)
            XCTAssertEqual(picture.start, 2, accuracy: 0.05)
            self.assertEnd(of: picture, at: 8.9, accuracy: Self.longestTimeAfterLastWrittenPicture)
            try await self.assertPictures(shown, in: movie)
            try FileManager.default.removeItem(at: movie)
        }
    }

    func testDamagedVideoOrTimesLeaveNoFile() async throws {
        try await self.writeShortVideo()
        let index = MeetingWindowMovie.index(in: self.directory)
        let damaged = [
            "not json",
            #"{"version":2,"startSeconds":1,"endSeconds":3,"status":"interrupted"}"#,
            #"{"version":1,"startSeconds":3,"endSeconds":1,"status":"interrupted"}"#,
            #"{"version":1,"startSeconds":1,"status":"interrupted"}"#
        ]
        for text in damaged {
            try Data(text.utf8).write(to: index)
            try await self.assertRefused(text, check: { XCTAssertEqual(($0 as? CocoaError)?.code, .fileReadCorruptFile, text) })
        }
        try FileManager.default.removeItem(at: index)
        try await self.assertRefused("no times", check: { XCTAssertEqual(($0 as? CocoaError)?.code, .fileReadCorruptFile) })

        try Data("not a movie".utf8).write(to: MeetingWindowMovie.url(in: self.directory))
        try MeetingWindowMovie(startSeconds: 1, endSeconds: 3, status: .interrupted).save(in: self.directory)
        try await self.assertRefused("unreadable video")
        try MeetingWindowMovie(startSeconds: 1, endSeconds: nil, status: .recording).save(in: self.directory)
        try await self.assertRefused("unreadable video that was never closed")
    }

    func testVideoOfAMeetingThatIsStillRecordedIsNotDownloaded() async throws {
        try await self.writeShortVideo()
        var live = try XCTUnwrap(self.session)
        live.state = .recording
        live.endedAt = nil
        for hasClosedSound in [true, false] {
            if !hasClosedSound {
                for index in live.audioTracks.indices { live.audioTracks[index].chunks = [] }
            }
            try await self.store.save(live)
            for (end, status) in [(nil, .recording), (3, .limitReached), (3, .permission)] as [(Double?, Status)] {
                try MeetingWindowMovie(startSeconds: 1, endSeconds: end, status: status).save(in: self.directory)
                try await self.assertRefused(
                    "\(status.rawValue), closed sound: \(hasClosedSound)",
                    check: { XCTAssertEqual(($0 as? CocoaError)?.code, .fileReadNoPermission) }
                )
            }
        }
    }

    func testVideoCutOffIsDownloadedAsItIsAfterTheSoundWasDeleted() async throws {
        try await self.writeShortVideo()
        try MeetingWindowMovie(startSeconds: 1, endSeconds: nil, status: .recording).save(in: self.directory)
        var deleted = try XCTUnwrap(self.session)
        for index in deleted.audioTracks.indices { deleted.audioTracks[index].chunks = [] }
        deleted.retention.audioDeletedAt = Date()
        try await self.store.save(deleted)
        try await self.store.deleteAudioFiles(for: deleted.id)
        let movie = try await self.download()
        XCTAssertEqual(try self.downloads(), [movie.lastPathComponent])
        XCTAssertEqual(movie.pathExtension, "mov")
        XCTAssertEqual(try Data(contentsOf: movie), try Data(contentsOf: MeetingWindowMovie.url(in: self.directory)))
        XCTAssertFalse(MeetingAudioReading.isActive(self.session.id))
    }

    func testFullDiskLeavesNoPartOfTheFileAndTheOriginals() async throws {
        try await self.writeShortVideo()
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
        try await self.writeShortVideo()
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
