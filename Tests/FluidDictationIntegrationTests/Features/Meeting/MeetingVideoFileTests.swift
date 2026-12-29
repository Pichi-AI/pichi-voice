import AVFoundation
@testable import FluidVoice_Debug
import VideoToolbox
import XCTest

/// Every frame has a brightness of its own, so a decoded picture tells which frame it was.
final class MeetingVideoFileTests: XCTestCase {
    private typealias File = MeetingVideoFile
    private static let start = 5000.0
    private static let frameRate = 5
    private var directory = URL(fileURLWithPath: "/")

    override func setUpWithError() throws {
        self.directory = FileManager.default.temporaryDirectory.appendingPathComponent("meeting-video-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: self.tracks, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: self.directory) }

    // MARK: - An ordinary recording

    func testClosedFileShowsEveryFrameAtItsTimeAndSaysWhenOnTheHostClock() async throws {
        let frames = try VideoFrames.numbered(50)
        let file = File(sessionDirectory: self.directory)
        for frame in frames { try file.append(frame) }
        try file.close(at: Self.time(50))

        let shown = try await self.shown(self.url)
        XCTAssertEqual(shown.frames, Array(0..<50))
        XCTAssertEqual(shown.seconds, (0..<50).map { Double($0) / 5 })
        XCTAssertEqual(shown.duration, 10, accuracy: 0.001)
        XCTAssertEqual(shown.keys, [0])
        let timeline = try self.timeline()
        XCTAssertEqual(Double(timeline.origin) / Double(timeline.timescale), Self.start)
        XCTAssertEqual(timeline.events.map(\.kind), [.fragment, .fragment, .fragment, .fragment, .fragment, .end])
        XCTAssertEqual(timeline.events.map { self.second($0.at) }, [0, 2, 4, 6, 8, 10])
        XCTAssertEqual(timeline.events.compactMap(\.frames), [10, 10, 10, 10, 10])
    }

    func testColorsOfTheFileAreThoseOfTheSource() async throws {
        let colors: [VideoFrames.Color] = [(220, 40, 40), (40, 200, 40), (50, 60, 220), (230, 200, 40), (200, 200, 200)]
        // The encoder repeats the color space inside its stream. Without that only the file's own description is left.
        for isTaggedInStream in [true, false] {
            let file = File(sessionDirectory: self.directory)
            for frame in try VideoFrames.encode(colors, isTaggedInStream: isTaggedInStream) { try file.append(frame) }
            try file.close(at: Self.time(colors.count))

            let asset = AVURLAsset(url: self.url)
            let tracks = try await asset.loadTracks(withMediaType: .video)
            let formats = try await XCTUnwrap(tracks.first).load(.formatDescriptions)
            let format = try XCTUnwrap(formats.first)
            for (key, value) in VideoFrames.colorSpace {
                XCTAssertEqual(CMFormatDescriptionGetExtension(format, extensionKey: key) as? String, value as String)
            }
            let pictures = try await VideoFrames.pictures(self.url)
            XCTAssertEqual(pictures.count, colors.count)
            for (picture, color) in zip(pictures, colors) {
                XCTAssertEqual(Double(picture.red), Double(color.red), accuracy: 6, "\(color) \(isTaggedInStream)")
                XCTAssertEqual(Double(picture.green), Double(color.green), accuracy: 6, "\(color) \(isTaggedInStream)")
                XCTAssertEqual(Double(picture.blue), Double(color.blue), accuracy: 6, "\(color) \(isTaggedInStream)")
            }
            try self.removeFiles()
        }
    }

    func testPictureStaysWhileNothingIsRecordedAndTheReasonIsKept() async throws {
        let frames = try VideoFrames.numbered(23)
        let file = File(sessionDirectory: self.directory)
        for frame in frames[..<13] { try file.append(frame) }
        try file.interrupt(.paused, at: Self.time(13))
        try file.interrupt(.paused, at: Self.time(14))
        let paused = try await self.shown(self.url)
        XCTAssertEqual(paused.frames, Array(0..<13), "The last fragment does not wait for the end of the pause")
        for frame in frames[13...] { try file.append(frame.moved(by: 30)) }
        try file.flush(at: Self.time(53))
        let running = try await self.shown(self.url)
        XCTAssertEqual(running.frames, Array(0..<23))
        try file.close(at: Self.time(100))

        let shown = try await self.shown(self.url)
        XCTAssertEqual(shown.frames, Array(0..<23))
        XCTAssertEqual(shown.seconds[12...13], [2.4, 8.6])
        XCTAssertEqual(shown.duration, 20, accuracy: 0.001, "The last picture stays until the end of the video")
        let events = try self.timeline().events
        XCTAssertEqual(events.filter { $0.kind == .gap }.map(\.reason), [.paused])
        XCTAssertEqual(events.map { self.second($0.at) }, [0, 2, 2.6, 8.6, 20])
    }

    // MARK: - Cut off

    func testFileCutAnywhereShowsAllWholeFragmentsBeforeAndAfterRecovery() async throws {
        let whole = try self.unclosedFile(frames: 34)
        let starts = Self.fragmentStarts(whole)
        XCTAssertEqual(starts.count, 3)
        let last = starts[2]
        let headerEnd = last + Int(whole.bigEndian32(last)) + 8
        let cuts = [(whole.count, 3), (whole.count - 1, 2), (headerEnd + 5, 2), (headerEnd - 4, 2), (last + 60, 2), (last + 3, 2), (last, 2), (starts[1] + 20, 1)]
        for (length, fragments) in cuts {
            for zeros in [0, 700] {
                try self.place(whole.prefix(length) + Data(count: zeros))
                // Players trust a whole fragment header even without its frames. Only a power failure leaves that.
                if length <= last + 60 || length == whole.count {
                    let shown = try await self.shown(self.url)
                    XCTAssertEqual(shown.frames, Array(0..<(10 * fragments)), "cut at \(length)")
                }
                try File.recover(sessionDirectory: self.directory)
                let recovered = try Data(contentsOf: self.url)
                let shown = try await self.shown(self.url)
                XCTAssertEqual(shown.frames, Array(0..<(10 * fragments)), "cut at \(length), \(zeros) zeros")
                XCTAssertEqual(shown.duration, Double(2 * fragments), accuracy: 0.001)
                XCTAssertEqual(recovered[32..<36], Data("mdat".utf8), "The index is in place")
                try File.recover(sessionDirectory: self.directory)
                XCTAssertEqual(try Data(contentsOf: self.url), recovered, "A second recovery changes nothing")
            }
        }
    }

    func testProcessKilledBetweenAnyTwoWritesLeavesAPlayableFile() async throws {
        let frames = try VideoFrames.numbered(24)
        let disk = Disk()
        let file = File(sessionDirectory: self.directory, write: disk.write)
        for frame in frames[..<11] { try file.append(frame) }
        disk.keepCopies(of: self.url)
        for frame in frames[11...] { try file.append(frame) }
        try file.close(at: Self.time(24))
        let copies = disk.copies
        XCTAssertGreaterThan(copies.count, 15, "Every frame is a write of its own")
        var counts: [Int] = []
        let copy = self.directory.appendingPathComponent("copy.mp4")
        for data in copies {
            try data.write(to: copy)
            let shown = try await self.shown(copy)
            XCTAssertEqual(shown.frames, Array(0..<shown.frames.count))
            counts.append(shown.frames.count)
        }
        XCTAssertEqual(Set(counts), [10, 20, 24])
        XCTAssertEqual(counts, counts.sorted())
    }

    func testZerosInTheLastFragmentAreFoundByTheirChecksum() async throws {
        var whole = try self.unclosedFile(frames: 34)
        whole.replaceSubrange((whole.count - 40)..., with: Data(count: 40))
        try self.place(whole)
        try File.recover(sessionDirectory: self.directory)
        let shown = try await self.shown(self.url)
        XCTAssertEqual(shown.frames, Array(0..<20))
    }

    func testPowerLostWhileFinishingLeavesAFileThatCanBeFinishedAgain() async throws {
        let frames = try VideoFrames.numbered(24)
        let file = File(sessionDirectory: self.directory)
        for frame in frames { try file.append(frame) }
        try file.close(at: Self.time(24))
        let closed = try Data(contentsOf: self.url)
        let indexStart = 28 + Int(closed.bigEndian32(40))

        var unmarked = closed
        unmarked.replaceSubrange(28..<44, with: Data([0, 0, 0, 16]) + Data("free".utf8) + Data(count: 8))
        for left in [unmarked, unmarked.prefix(indexStart + 100), closed.prefix(indexStart + 100)] {
            try self.place(left)
            try File.recover(sessionDirectory: self.directory)
            XCTAssertEqual(try Data(contentsOf: self.url), closed)
        }
    }

    func testDamageBeforeLaterVideoIsLeftForLaterRecovery() throws {
        var damaged = try self.unclosedFile(frames: 34)
        damaged[Self.fragmentStarts(damaged)[1] + 300] ^= 0xFF
        try self.place(damaged)
        XCTAssertThrowsError(try File.recover(sessionDirectory: self.directory)) { XCTAssertEqual($0 as? File.Failure, .damaged) }
        XCTAssertEqual(try Data(contentsOf: self.url), damaged)
    }

    func testRecoveryLeavesARunningFileAndAForeignFileAlone() throws {
        let frames = try VideoFrames.numbered(24)
        let file = File(sessionDirectory: self.directory)
        for frame in frames { try file.append(frame) }
        let running = try Data(contentsOf: self.url)
        try File.recover(sessionDirectory: self.directory)
        XCTAssertEqual(try Data(contentsOf: self.url), running)
        try file.close(at: Self.time(24))

        let foreign = Data("not a video, but long enough to hold a header of forty-four bytes".utf8)
        try self.place(foreign)
        XCTAssertThrowsError(try File.recover(sessionDirectory: self.directory)) { XCTAssertEqual($0 as? File.Failure, .notAVideo) }
        XCTAssertThrowsError(try File(sessionDirectory: self.directory).append(frames[0])) { XCTAssertEqual($0 as? File.Failure, .cannotOpen(EEXIST)) }
        XCTAssertEqual(try Data(contentsOf: self.url), foreign)
    }

    func testTornTimesKeepEveryWholeEntry() throws {
        try self.place(self.unclosedFile(frames: 34))
        let whole = try Data(contentsOf: self.timelineURL)
        let events = try self.timeline().events
        XCTAssertEqual(events.count, 3)
        for (torn, count) in [(whole.dropLast(1), 3), (whole.dropLast(3), 3), (whole.dropLast(12), 2), (whole.dropLast(12) + Data(count: 50), 2)] {
            try torn.write(to: self.timelineURL)
            try self.reopenForRecovery()
            XCTAssertEqual(try self.timeline().events, Array(events.prefix(count)))
        }
    }

    // MARK: - A refusing disk

    func testDiskThatRefusesOrTakesPartsLosesNothing() async throws {
        let frames = try VideoFrames.numbered(50)
        let expected = try self.closedFile(frames)
        let starts = Self.fragmentStarts(expected.video)
        for budget in [0, 50, 400, starts[2] - starts[1] - 100, starts[2] - starts[1] + 200] {
            let disk = Disk()
            let file = File(sessionDirectory: self.directory, write: disk.write)
            for (index, frame) in frames.enumerated() {
                if index == 12 { disk.refuse(after: budget) }
                if index == 38 { disk.accept() }
                let status = try file.append(frame)
                if (31..<38).contains(index) {
                    XCTAssertEqual(status.diskError, ENOSPC)
                    XCTAssertGreaterThan(status.waitingBytes, 0)
                    XCTAssertFalse(status.needsKeyFrame)
                }
                if index == 38 { XCTAssertNil(status.diskError) }
                if index == 35 {
                    let shown = try await self.shown(self.url)
                    XCTAssertEqual(shown.frames, Array(0..<shown.frames.count), "What the disk has stays readable")
                    XCTAssertGreaterThanOrEqual(shown.frames.count, 10)
                }
            }
            try file.close(at: Self.time(50))
            XCTAssertEqual(try Data(contentsOf: self.url), expected.video, "budget \(budget)")
            XCTAssertEqual(try Data(contentsOf: self.timelineURL), expected.timeline, "budget \(budget)")
            try self.removeFiles()
        }
    }

    func testDiskThatRefusesFromTheFirstByteGetsTheWholeFileLater() throws {
        let frames = try VideoFrames.numbered(24)
        let expected = try self.closedFile(frames)
        let disk = Disk()
        disk.refuse(after: 10)
        let file = File(sessionDirectory: self.directory, write: disk.write)
        for frame in frames { XCTAssertEqual(try file.append(frame).diskError, ENOSPC) }
        disk.accept()
        try file.close(at: Self.time(24))
        XCTAssertEqual(try Data(contentsOf: self.url), expected.video)
    }

    func testFullMemoryRefusesFramesUntilAKeyFrameFits() async throws {
        let frames = try VideoFrames.numbered(50, keys: [0, 30, 40])
        let disk = Disk()
        let file = File(sessionDirectory: self.directory, write: disk.write)
        for frame in frames[..<12] { try file.append(frame) }
        disk.refuse(after: 0)
        var kept = Array(0..<12), most = 0
        for index in 12..<35 {
            let status = try file.append(frames[index].padded(by: 1 << 20))
            most = max(most, status.waitingBytes)
            if !status.needsKeyFrame { kept.append(index) }
        }
        XCTAssertEqual(kept.last, 18, "Seven frames of a megabyte fit under eight")
        XCTAssertLessThanOrEqual(most, 8 * 1024 * 1024)
        XCTAssertGreaterThan(most, 7 * 1024 * 1024)
        disk.accept()
        for index in 35..<50 {
            let status = try file.append(frames[index])
            XCTAssertEqual(status.needsKeyFrame, index < 40)
            XCTAssertNil(status.diskError)
        }
        try file.close(at: Self.time(50))
        let shown = try await self.shown(self.url)
        XCTAssertEqual(shown.frames, kept + Array(40..<50))
        XCTAssertEqual(shown.seconds.last, 9.8)
        XCTAssertEqual(try self.timeline().events.compactMap(\.reason), [.diskBehind])
    }

    func testLongRecordingKeepsNothingInMemoryAndRewritesNothing() throws {
        let format = try XCTUnwrap(VideoFrames.numbered(1).first).format
        let disk = Disk()
        let file = File(sessionDirectory: self.directory, write: disk.write)
        var most = 0
        for index in 0..<18_000 {
            let frame = File.Frame(data: Data(repeating: UInt8(index % 251), count: 40), time: Self.time(index), isKey: index % 50 == 0, format: format)
            most = max(most, try file.append(frame).waitingBytes)
        }
        XCTAssertLessThan(most, 1000)
        let written = disk.written, onDisk = try Data(contentsOf: self.url).count + Data(contentsOf: self.timelineURL).count
        XCTAssertLessThan(written - onDisk, 1800 * 4, "Only the end of the list of times is written again")
        try file.close(at: Self.time(18_000))
        XCTAssertEqual(try self.timeline().events.count, 1801)
    }

    // MARK: - Closing

    func testRefusedCloseCanBeTriedAgainAndASecondCloseChangesNothing() async throws {
        let frames = try VideoFrames.numbered(24)
        let expected = try self.closedFile(frames)
        for budget in [0, expected.video.count - self.contentLength(expected.video) - 10] {
            let disk = Disk()
            let file = File(sessionDirectory: self.directory, write: disk.write)
            for frame in frames { try file.append(frame) }
            try file.flush(at: Self.time(24))
            disk.refuse(after: budget)
            XCTAssertThrowsError(try file.close(at: Self.time(24))) { XCTAssertEqual($0 as? File.Failure, .writeFailed(ENOSPC)) }
            let shown = try await self.shown(self.url)
            XCTAssertEqual(shown.frames, Array(0..<24), "The file stays readable without its index")
            XCTAssertThrowsError(try file.append(frames[0])) { XCTAssertEqual($0 as? File.Failure, .closed) }
            disk.accept()
            try file.close(at: Self.time(24))
            XCTAssertEqual(try Data(contentsOf: self.url), expected.video)
            try file.close(at: Self.time(90))
            XCTAssertEqual(try Data(contentsOf: self.url), expected.video)
            XCTAssertEqual(try self.timeline().events.filter { $0.kind == .end }.count, 1)
            try self.removeFiles()
        }
    }

    func testClosingWithoutFramesLeavesNoFile() throws {
        let file = File(sessionDirectory: self.directory)
        try file.interrupt(.sourceUnavailable, at: Self.time(0))
        try file.flush(at: Self.time(1))
        try file.close(at: Self.time(2))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: self.tracks.path), [])
        XCTAssertThrowsError(try file.append(VideoFrames.numbered(1)[0])) { XCTAssertEqual($0 as? File.Failure, .closed) }
        try File.recover(sessionDirectory: self.directory)
    }

    func testDeletedSoundOrMeetingNeverComesBack() throws {
        let frames = try VideoFrames.numbered(40)
        for deleted in [self.tracks, self.directory] {
            for closesAtOnce in [true, false] {
                try FileManager.default.createDirectory(at: self.tracks, withIntermediateDirectories: true)
                let file = File(sessionDirectory: self.directory)
                for frame in frames[..<15] { try file.append(frame) }
                try FileManager.default.removeItem(at: deleted)
                if !closesAtOnce {
                    XCTAssertThrowsError(try frames[15...].forEach { try file.append($0) }) { XCTAssertEqual($0 as? File.Failure, .removed) }
                    XCTAssertThrowsError(try file.append(frames[39])) { XCTAssertEqual($0 as? File.Failure, .removed) }
                }
                try file.close(at: Self.time(40))
                try File.recover(sessionDirectory: self.directory)
                XCTAssertFalse(FileManager.default.fileExists(atPath: deleted.path))
            }
        }
    }

    func testFirstFrameAfterDeletionCreatesNoFolder() throws {
        let file = File(sessionDirectory: self.directory)
        try FileManager.default.removeItem(at: self.tracks)
        XCTAssertThrowsError(try file.append(VideoFrames.numbered(1)[0])) { XCTAssertEqual($0 as? File.Failure, .cannotOpen(ENOENT)) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: self.tracks.path))
    }

    // MARK: - Frames that do not fit

    func testFramesOutOfOrderAreRefusedUntilAKeyFrame() async throws {
        let frames = try VideoFrames.numbered(20, keys: [0, 10])
        let file = File(sessionDirectory: self.directory)
        XCTAssertTrue(try file.append(frames[1]).needsKeyFrame, "A file begins with a key frame")
        for frame in frames[..<5] { XCTAssertFalse(try file.append(frame).needsKeyFrame) }
        XCTAssertTrue(try file.append(frames[3]).needsKeyFrame)
        for index in 5..<20 { XCTAssertEqual(try file.append(frames[index]).needsKeyFrame, index < 10) }
        try file.close(at: Self.time(20))
        let shown = try await self.shown(self.url)
        XCTAssertEqual(shown.frames, Array(0..<5) + Array(10..<20))
    }

    func testRestartedEncoderGoesOnInTheSameFileAndAnotherFormatDoesNot() async throws {
        let first = try VideoFrames.numbered(5), restarted = try VideoFrames.numbered(12), larger = try VideoFrames.numbered(1, width: 640)
        let file = File(sessionDirectory: self.directory)
        for frame in first { try file.append(frame) }
        XCTAssertThrowsError(try file.append(larger[0].moved(by: 5))) { XCTAssertEqual($0 as? File.Failure, .formatChanged) }
        for frame in restarted { try file.append(frame.moved(by: 6)) }
        try file.close(at: Self.time(18))
        let shown = try await self.shown(self.url)
        XCTAssertEqual(shown.frames, Array(0..<5) + Array(0..<12))

        var other: CMFormatDescription?
        CMVideoFormatDescriptionCreate(allocator: nil, codecType: kCMVideoCodecType_H264, width: 320, height: 192, extensions: nil, formatDescriptionOut: &other)
        let frame = File.Frame(data: Data([1]), time: Self.time(0), isKey: true, format: try XCTUnwrap(other))
        try self.removeFiles()
        XCTAssertThrowsError(try File(sessionDirectory: self.directory).append(frame)) { XCTAssertEqual($0 as? File.Failure, .unsupportedFormat) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: self.tracks.path), [])
    }

    // MARK: - Support

    private var tracks: URL { self.directory.appendingPathComponent("tracks", isDirectory: true) }
    private var url: URL { File.url(in: self.directory) }
    private var timelineURL: URL { File.timelineURL(in: self.directory) }

    nonisolated static func time(_ frame: Int) -> CMTime {
        CMTime(seconds: Self.start, preferredTimescale: 1_000_000_000) + CMTime(value: CMTimeValue(frame), timescale: CMTimeScale(Self.frameRate))
    }

    private func second(_ ticks: Int64) -> Double { Double(ticks - Int64(Self.start) * Int64(File.timescale)) / Double(File.timescale) }

    private func timeline() throws -> File.Timeline { try JSONDecoder().decode(File.Timeline.self, from: Data(contentsOf: self.timelineURL)) }

    private func place(_ data: Data) throws { try data.write(to: self.url) }

    private func removeFiles() throws {
        for name in try FileManager.default.contentsOfDirectory(atPath: self.tracks.path) {
            try FileManager.default.removeItem(at: self.tracks.appendingPathComponent(name))
        }
    }

    private func closedFile(_ frames: [File.Frame]) throws -> (video: Data, timeline: Data) {
        let file = File(sessionDirectory: self.directory)
        for frame in frames { try file.append(frame) }
        try file.close(at: Self.time(frames.count))
        defer { try? self.removeFiles() }
        return try (Data(contentsOf: self.url), Data(contentsOf: self.timelineURL))
    }

    /// What a killed process leaves: the writer goes away without closing, and its files stay.
    private func unclosedFile(frames count: Int) throws -> Data {
        let file = File(sessionDirectory: self.directory)
        for frame in try VideoFrames.numbered(count) { try file.append(frame) }
        return try Data(contentsOf: self.url)
    }

    private func reopenForRecovery() throws {
        var video = try Data(contentsOf: self.url)
        if video[32..<36] == Data("mdat".utf8) {
            video = video.prefix(self.contentLength(video))
            video.replaceSubrange(28..<44, with: Data([0, 0, 0, 16]) + Data("free".utf8) + Data(count: 8))
        }
        try self.place(video)
        try File.recover(sessionDirectory: self.directory)
    }

    private func contentLength(_ closed: Data) -> Int { 28 + Int(closed.bigEndian32(40)) }

    private static func fragmentStarts(_ data: Data) -> [Int] {
        var starts: [Int] = [], offset = 44
        while offset + 8 <= data.count, data.bigEndian32(offset) >= 8 {
            if data[(offset + 4)..<(offset + 8)] == Data("moof".utf8) { starts.append(offset) }
            offset += Int(data.bigEndian32(offset))
        }
        return starts
    }

    private func shown(_ url: URL) async throws -> (frames: [Int], seconds: [Double], keys: [Int], duration: Double) {
        let pictures = try await VideoFrames.pictures(url)
        let duration = try await AVURLAsset(url: url).load(.duration)
        return (pictures.map { VideoFrames.index(of: $0) }, pictures.map { ($0.time.seconds * 1000).rounded() / 1000 },
                try await VideoFrames.keys(url), duration.seconds)
    }
}

private nonisolated final class Disk: @unchecked Sendable {
    private let lock = NSLock()
    private var budget: Int?
    private var total = 0
    private var copied: URL?
    private var stored: [Data] = []

    var written: Int { self.lock.withLock { self.total } }
    func refuse(after bytes: Int) { self.lock.withLock { self.budget = bytes } }
    var copies: [Data] { self.lock.withLock { self.stored } }
    func keepCopies(of url: URL) { self.lock.withLock { self.copied = url } }
    func accept() { self.lock.withLock { self.budget = nil } }

    var write: MeetingVideoFile.Write {
        { file, bytes, offset in
            self.lock.withLock {
                if let copied = self.copied, let data = try? Data(contentsOf: copied) { self.stored.append(data) }
                let count = min(bytes.count, self.budget ?? bytes.count)
                guard count > 0 else { errno = ENOSPC; return -1 }
                if self.budget != nil { self.budget? -= count }
                self.total += count
                return pwrite(file, bytes.baseAddress, count, offset)
            }
        }
    }
}

nonisolated enum VideoFrames {
    typealias Color = (red: UInt8, green: UInt8, blue: UInt8)
    static let colorSpace: [(CFString, CFString)] = [
        (kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2),
        (kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2),
        (kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2),
    ]

    struct Picture { var time: CMTime; var red: UInt8; var green: UInt8; var blue: UInt8 }

    static func color(_ index: Int) -> Color { (UInt8(20 + 20 * (index / 10)), UInt8(20 + 20 * (index % 10)), 120) }

    static func index(of picture: Picture) -> Int {
        let digits = [picture.red, picture.green].map { Int(((Double($0) - 20) / 20).rounded()) }
        return digits[0] * 10 + digits[1]
    }

    static func numbered(_ count: Int, keys: Set<Int> = [0], width: Int = 320) throws -> [MeetingVideoFile.Frame] {
        try self.encode((0..<count).map(self.color), keys: keys, width: width)
    }

    static func encode(_ colors: [Color], keys: Set<Int> = [0], width: Int = 320, isTaggedInStream: Bool = true) throws -> [MeetingVideoFile.Frame] {
        var created: VTCompressionSession?
        VTCompressionSessionCreate(
            allocator: nil,
            width: Int32(width),
            height: 192,
            codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &created
        )
        let session = try XCTUnwrap(created)
        defer { VTCompressionSessionInvalidate(session) }
        var properties: [CFString: Any] = [
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_MaxKeyFrameInterval: 1000,
            kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_HEVC_Main_AutoLevel,
        ]
        if isTaggedInStream {
            properties[kVTCompressionPropertyKey_ColorPrimaries] = kCVImageBufferColorPrimaries_ITU_R_709_2
            properties[kVTCompressionPropertyKey_TransferFunction] = kCVImageBufferTransferFunction_ITU_R_709_2
            properties[kVTCompressionPropertyKey_YCbCrMatrix] = kCVImageBufferYCbCrMatrix_ITU_R_709_2
        }
        XCTAssertEqual(VTSessionSetProperties(session, propertyDictionary: properties as CFDictionary), noErr)
        let output = Output(addsColorSpace: !isTaggedInStream)
        for (index, color) in colors.enumerated() {
            let options = keys.contains(index) ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
            let status = VTCompressionSessionEncodeFrame(
                session,
                imageBuffer: try self.buffer(color, width: width),
                presentationTimeStamp: MeetingVideoFileTests.time(index),
                duration: .invalid,
                frameProperties: options,
                infoFlagsOut: nil
            ) { _, _, sample in output.add(sample) }
            XCTAssertEqual(status, noErr)
        }
        XCTAssertEqual(VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid), noErr)
        let frames = output.frames
        XCTAssertEqual(frames.count, colors.count)
        XCTAssertEqual(Set(frames.indices.filter { frames[$0].isKey }), keys)
        return frames
    }

    static func pictures(_ url: URL, atWidth part: Double = 0.5) async throws -> [Picture] {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var pictures: [Picture] = []
        while let sample = output.copyNextSampleBuffer() {
            guard let image = CMSampleBufferGetImageBuffer(sample) else { continue }
            CVPixelBufferLockBaseAddress(image, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(image)).assumingMemoryBound(to: UInt8.self)
            let pixel = base + CVPixelBufferGetHeight(image) / 2 * CVPixelBufferGetBytesPerRow(image) + Int(Double(CVPixelBufferGetWidth(image)) * part) * 4
            pictures.append(.init(time: CMSampleBufferGetPresentationTimeStamp(sample), red: pixel[2], green: pixel[1], blue: pixel[0]))
        }
        XCTAssertEqual(reader.status, .completed, "\(String(describing: reader.error))")
        return pictures
    }

    static func keys(_ url: URL) async throws -> [Int] {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: try XCTUnwrap(tracks.first), outputSettings: nil)
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var keys: [Int] = [], index = 0
        while let sample = output.copyNextSampleBuffer() {
            guard CMSampleBufferGetNumSamples(sample) > 0 else { continue }
            if self.isKey(sample) { keys.append(index) }
            index += CMSampleBufferGetNumSamples(sample)
        }
        return keys
    }

    private static func isKey(_ sample: CMSampleBuffer) -> Bool {
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        return attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool != true
    }

    /// The BT.709 values of the color, without saying that they are, or the BT.601 ones, saying it.
    static func buffer(_ color: Color, width: Int, height: Int = 192, isBT601: Bool = false) throws -> CVPixelBuffer {
        var created: CVPixelBuffer?
        let format = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        CVPixelBufferCreate(nil, width, height, format, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &created)
        let buffer = try XCTUnwrap(created)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let red = Double(color.red) / 255, green = Double(color.green) / 255, blue = Double(color.blue) / 255
        let (redPart, bluePart) = isBT601 ? (0.299, 0.114) : (0.2126, 0.0722)
        let luma = redPart * red + (1 - redPart - bluePart) * green + bluePart * blue
        let y = UInt8((16 + 219 * luma).rounded())
        let cb = UInt8((128 + 224 * (blue - luma) / (2 - 2 * bluePart)).rounded()), cr = UInt8((128 + 224 * (red - luma) / (2 - 2 * redPart)).rounded())
        memset(CVPixelBufferGetBaseAddressOfPlane(buffer, 0), Int32(y), CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) * height)
        var pattern = [cb, cr, cb, cr]
        memset_pattern4(try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(buffer, 1)), &pattern, CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) * height / 2)
        if isBT601 {
            for (key, value) in self.colorSpace { CVBufferSetAttachment(buffer, key, value, .shouldPropagate) }
            CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_601_4, .shouldPropagate)
        }
        return buffer
    }

    private final class Output: @unchecked Sendable {
        private let lock = NSLock()
        private let addsColorSpace: Bool
        private var stored: [MeetingVideoFile.Frame] = []
        init(addsColorSpace: Bool) { self.addsColorSpace = addsColorSpace }
        var frames: [MeetingVideoFile.Frame] { self.lock.withLock { self.stored } }

        func add(_ sample: CMSampleBuffer?) {
            guard let sample, let block = CMSampleBufferGetDataBuffer(sample), var format = CMSampleBufferGetFormatDescription(sample) else { return }
            var data = Data(count: CMBlockBufferGetDataLength(block))
            _ = data.withUnsafeMutableBytes { bytes in
                bytes.baseAddress.map { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes.count, destination: $0) }
            }
            if self.addsColorSpace {
                var extensions = CMFormatDescriptionGetExtensions(format) as? [CFString: Any] ?? [:]
                XCTAssertNil(extensions[kCVImageBufferYCbCrMatrixKey], "The encoder says nothing by itself")
                extensions.merge(VideoFrames.colorSpace) { $1 }
                let size = CMVideoFormatDescriptionGetDimensions(format)
                var tagged: CMFormatDescription?
                CMVideoFormatDescriptionCreate(
                    allocator: nil,
                    codecType: kCMVideoCodecType_HEVC,
                    width: size.width,
                    height: size.height,
                    extensions: extensions as CFDictionary,
                    formatDescriptionOut: &tagged
                )
                format = tagged ?? format
            }
            let frame = MeetingVideoFile.Frame(data: data, time: CMSampleBufferGetPresentationTimeStamp(sample), isKey: VideoFrames.isKey(sample), format: format)
            self.lock.withLock { self.stored.append(frame) }
        }
    }
}

private nonisolated extension MeetingVideoFile.Frame {
    func moved(by frames: Int) -> Self {
        var frame = self
        frame.time = CMTimeAdd(frame.time, CMTime(value: CMTimeValue(frames), timescale: 5))
        return frame
    }

    /// Filler data, which a decoder passes over.
    func padded(by count: Int) -> Self {
        var frame = self
        withUnsafeBytes(of: UInt32(count + 3).bigEndian) { frame.data.append(contentsOf: $0) }
        frame.data.append(contentsOf: [38 << 1, 1])
        frame.data.append(Data(repeating: 0xFF, count: count))
        frame.data.append(0x80)
        return frame
    }
}

private nonisolated extension Data {
    func bigEndian32(_ offset: Int) -> UInt32 { self[offset..<(offset + 4)].reduce(0) { $0 << 8 | UInt32($1) } }
}
