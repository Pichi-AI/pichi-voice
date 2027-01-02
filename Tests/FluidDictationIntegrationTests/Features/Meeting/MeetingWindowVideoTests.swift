@preconcurrency import AVFoundation
@testable import FluidVoice_Debug
import Foundation
import os
@preconcurrency import ScreenCaptureKit
import XCTest

@MainActor
final class MeetingWindowVideoTests: XCTestCase {
    private typealias Status = MeetingWindowMovie.Status
    private let origin = CMTime(value: 100, timescale: 1)
    private var folder: URL!

    override func setUp() async throws {
        try await super.setUp()
        folder = PichiMeetingUIFixtures.temporaryDirectory("MeetingWindowVideoTests")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("tracks"), withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let folder { try FileManager.default.removeItem(at: folder) }
        try await super.tearDown()
    }

    private final nonisolated class Source: MeetingWindowVideoSource, @unchecked Sendable {
        private let lock = NSLock()
        private var starts = 0
        private var stops = 0
        private var checks = 0
        private var rejection: Status?
        var started: Bool { lock.withLock { starts == 1 } }
        var attempts: Int { lock.withLock { starts } }
        var joined: Bool { lock.withLock { stops == 1 } }
        var verified: Int { lock.withLock { checks } }
        func refuse(_ status: Status) { lock.withLock { rejection = status } }
        func start(_ input: MeetingWindowVideoInput, quality: MeetingVideoQuality) async throws -> MeetingVideoEncoding {
            lock.withLock { starts += 1 }
            try verify()
            return MeetingVideoEncoding(size: CGSize(width: 1280, height: 720), quality: quality)
        }
        func verify() throws {
            try lock.withLock {
                if let rejection { throw rejection }
                checks += 1
            }
        }
        private var renewals = 0
        var restarted: Int { lock.withLock { renewals } }
        func restart(_ input: MeetingWindowVideoInput) async throws { lock.withLock { renewals += 1 } }
        func acceptCurrentTitle() { lock.withLock { if rejection == .waiting { rejection = nil } } }
        func allow() { lock.withLock { rejection = nil } }
        func stop() async { lock.withLock { stops += 1 } }
    }

    private final nonisolated class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var time: CMTime
        init(_ time: CMTime) { self.time = time }
        var now: CMTime { lock.withLock { time } }
        func set(_ value: CMTime) { lock.withLock { time = value } }
    }

    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw Status.unavailable
    }

    private func image(_ value: Int32 = 40, width: Int = 1280) throws -> CVPixelBuffer {
        var image: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        XCTAssertEqual(CVPixelBufferCreate(nil, width, 720, kCVPixelFormatType_32BGRA, attributes, &image), kCVReturnSuccess)
        let frame = try XCTUnwrap(image)
        CVPixelBufferLockBaseAddress(frame, [])
        defer { CVPixelBufferUnlockBaseAddress(frame, []) }
        memset(try XCTUnwrap(CVPixelBufferGetBaseAddress(frame)), value, CVPixelBufferGetDataSize(frame))
        return frame
    }

    func testPrivacyAndNoFileCannotStartScreenCapture() {
        let profile = PrivateProfileStorage.current
        let choice = MeetingVideoWindow(
            id: 10,
            processID: 23,
            bundleID: "test",
            application: "App",
            title: "Target",
            generation: profile.generation
        )
        let mic = MeetingMicrophoneIdentity(captureDeviceID: "mic", displayName: "Synthetic")
        var config = MeetingCaptureConfiguration(mode: .onlineCall, title: "T", applicationAudioScope: .systemAudio, microphone: mic)
        func denied(_ configuration: MeetingCaptureConfiguration) {
            let session = MeetingSession(configuration: configuration, timebase: PichiMeetingUIFixtures.timebase)
            XCTAssertNil(MeetingWindowVideoCapture.begin(session: session, configuration: configuration, directory: folder, origin: origin))
        }
        denied(config)
        config.windowVideo = choice
        config.audioStorageMode = .memoryOnly
        denied(config)
        config.audioStorageMode = .retainedFiles
        config.requiresEncryptedPersistence = true
        denied(config)
        config.requiresEncryptedPersistence = nil
        config.mode = .inRoom
        denied(config)
        config.mode = .onlineCall
        config.applicationAudioScope = .selectedApplication
        config.application = .init(bundleIdentifier: "test", processID: 24, displayName: "A replacement")
        denied(config)
        XCTAssertFalse(FileManager.default.fileExists(atPath: MeetingWindowMovie.url(in: folder).path))
    }

    func testBothQualityBoundsAndMailboxKeepOnlyTheNewestPicture() async throws {
        let wide = MeetingVideoEncoding(size: .init(width: 4000, height: 1000), quality: .p720)
        let tall = MeetingVideoEncoding(size: .init(width: 1001, height: 2250), quality: .p1080)
        XCTAssertEqual(wide.width, 1280)
        XCTAssertEqual(wide.height, 320)
        XCTAssertEqual(wide.bitsPerSecond, 170_000)
        XCTAssertEqual(tall.width % 2, 0)
        XCTAssertEqual(tall.height, 1080)
        XCTAssertEqual(tall.bitsPerSecond, 400_000)
        let input = MeetingWindowVideoInput()
        let picture = try image()
        for index in 1...100 { input.offer(picture, at: CMTime(value: Int64(index), timescale: 1)) }
        input.stop(.windowChanged)
        input.offer(picture, at: .zero)
        input.stop(.completed)
        var times: [Double] = []
        for await frame in input.frames { times.append(frame.time.seconds) }
        XCTAssertEqual(times, [100])
        XCTAssertEqual(input.end?.0, .windowChanged)
    }

    func testHeartbeatCannotReplaceTheOnlyPendingSlideOrMoveItsTimestamp() async throws {
        let input = MeetingWindowVideoInput()
        let slide = try image(200)
        let changed = origin + CMTime(value: 2, timescale: 1)
        input.offer(nil, at: origin)
        input.offer(try image(), at: origin + CMTime(value: 1, timescale: 1))
        input.offer(slide, at: changed)
        for second in 3...30 { input.offer(nil, at: origin + CMTime(value: Int64(second), timescale: 1)) }
        input.stop(.completed)
        var delivered: [MeetingWindowVideoInput.Frame] = []
        for await frame in input.frames { delivered.append(frame) }
        XCTAssertEqual(delivered.map(\.time), [changed])
        XCTAssertTrue(delivered.first?.pixels === slide)
    }

    func testAfterSlideDeliveryTicksResumeAndStopClosesBothProducers() async throws {
        let input = MeetingWindowVideoInput()
        let slide = try image()
        var stream = input.frames.makeAsyncIterator()
        input.offer(slide, at: origin)
        let picture = await stream.next()
        XCTAssertTrue(picture?.pixels === slide)
        let lastTick = origin + CMTime(value: 2, timescale: 1)
        input.offer(nil, at: origin + CMTime(value: 1, timescale: 1))
        input.offer(nil, at: lastTick)
        input.stop(.paused, at: lastTick)
        input.offer(slide, at: lastTick + CMTime(value: 1, timescale: 1))
        input.offer(nil, at: lastTick + CMTime(value: 2, timescale: 1))
        input.stop(.completed)
        let heartbeat = await stream.next()
        XCTAssertEqual(heartbeat?.time, lastTick)
        XCTAssertNil(heartbeat?.pixels)
        let end = await stream.next()
        XCTAssertNil(end)
        XCTAssertEqual(input.end?.0, .paused)
        XCTAssertEqual(input.end?.1, lastTick)
    }

    func testThrottledSlideIsDecodedOnTheNextEligibleTickWithoutStaleReplacements() async throws {
        let encoding = MeetingVideoEncoding(size: .init(width: 1280, height: 720), quality: .p720)
        let writer = try MeetingWindowMovieWriter(directory: folder, origin: origin, encoding: encoding)
        let dark = try image(40), bright = try image(210)
        func at(_ ms: Int64) -> CMTime { origin + CMTime(value: ms, timescale: 1_000) }
        try writer.append(dark, at: at(0))
        try writer.append(try image(100), at: at(50))
        try writer.append(bright, at: at(150))
        try writer.append(dark, at: at(100)) // older than the pending slide
        try writer.append(dark, at: at(150)) // duplicate timestamp
        try writer.append(nil, at: at(160)) // still too soon for a picture
        try writer.append(nil, at: at(250))
        try writer.append(dark, at: at(200)) // older than the last encoded tick
        try writer.append(nil, at: at(350)) // too soon to repeat an unchanged slide
        try writer.append(nil, at: at(1_250))
        let status = await writer.finish(at: at(1_500), reason: .completed)
        XCTAssertEqual(status, .completed)
        let times = try await decodedSlideTimes(in: folder, encoding: encoding)
        XCTAssertEqual(times, [0, 0.25, 1.25])
    }

    func testCleanStopBeforeHeartbeatWritesThePendingSlideOnlyInsideTheRecording() async throws {
        let encoding = MeetingVideoEncoding(size: .init(width: 1280, height: 720), quality: .p720)
        let start = origin + CMTime(value: 2, timescale: 1)
        let dark = try image(40), bright = try image(210)
        let cases: [(Status, Int64)] = [
            (.completed, 800), (.completed, 200), (.completed, 120),
            (.paused, 800), (.windowChanged, 800), (.permission, 800), (.interrupted, 800), (.codec, 800)
        ]
        for (reason, milliseconds) in cases {
            let directory = folder.appendingPathComponent("\(reason.rawValue)-\(milliseconds)")
            try FileManager.default.createDirectory(at: directory.appendingPathComponent("tracks"), withIntermediateDirectories: true)
            let writer = try MeetingWindowMovieWriter(directory: directory, origin: origin, encoding: encoding)
            try writer.append(dark, at: start)
            try writer.append(bright, at: start + CMTime(value: 1, timescale: 10))
            let stop = start + CMTime(value: milliseconds, timescale: 1_000)
            let status = await writer.finish(at: stop, reason: reason)
            XCTAssertEqual(status, reason)
            let index = try XCTUnwrap(MeetingWindowMovie.read(in: directory))
            XCTAssertEqual(try XCTUnwrap(index.endSeconds), (stop - origin).seconds, accuracy: 0.0001)
            let times = try await decodedSlideTimes(in: directory, encoding: encoding)
            XCTAssertEqual(times, reason == .completed && milliseconds == 800 ? [0, 0.2] : [0], directory.lastPathComponent)
        }
    }

    private func decodedSlideTimes(in directory: URL, encoding: MeetingVideoEncoding) async throws -> [Double] {
        let asset = AVURLAsset(url: MeetingWindowMovie.url(in: directory))
        let video = try await asset.loadTracks(withMediaType: .video)
        let reader = try AVAssetReader(asset: asset)
        let format = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        let output = AVAssetReaderTrackOutput(track: try XCTUnwrap(video.first), outputSettings: format)
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var times: [Double] = []
        while let sample = output.copyNextSampleBuffer() {
            guard let frame = sample.imageBuffer else { continue }
            CVPixelBufferLockBaseAddress(frame, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(frame)).assumingMemoryBound(to: UInt8.self)
            let center = CVPixelBufferGetBytesPerRow(frame) * (encoding.height / 2) + 4 * (encoding.width / 2)
            XCTAssertEqual(Int(base[center]), times.isEmpty ? 40 : 210, accuracy: 10)
            times.append(sample.presentationTimeStamp.seconds)
        }
        XCTAssertEqual(reader.status, .completed)
        return times
    }

    func testRecordingPauseClosesCurrentOrStartingVideoWithoutTouchingAnotherSession() {
        let indicator = MeetingWindowVideoIndicator()
        let first = MeetingWindowVideoInput(), second = MeetingWindowVideoInput()
        let current = UUID(), next = UUID()
        indicator.pause(session: current)
        indicator.show(session: current, status: .starting, nearLimit: false, input: first)
        XCTAssertEqual(first.end?.0, .paused)
        indicator.show(session: next, status: .recording, nearLimit: false, input: second)
        indicator.pause(session: current)
        XCTAssertNil(second.end)
        indicator.pause(session: next)
        XCTAssertEqual(second.end?.0, .paused)
    }

    func testAVideoThatClosesLateDoesNotTakeThePlaceOfTheNextRecording() {
        let indicator = MeetingWindowVideoIndicator()
        let first = MeetingWindowVideoInput(), second = MeetingWindowVideoInput()
        let late = UUID(), current = UUID()
        indicator.show(session: late, status: .recording, nearLimit: false, input: first)
        indicator.show(session: current, status: .recording, nearLimit: false, input: second)
        indicator.show(session: late, status: .interrupted, nearLimit: false, input: first)
        XCTAssertEqual(indicator.session, current)
        XCTAssertEqual(indicator.status, .recording)
        indicator.stop(session: current)
        XCTAssertNotNil(second.end, "The current video can still be stopped")
        indicator.show(session: current, status: .completed, nearLimit: false, input: second)
        XCTAssertEqual(indicator.status, .completed)
        indicator.show(session: late, status: .recording, nearLimit: false, input: first)
        XCTAssertEqual(indicator.session, late, "A meeting that goes on shows its video again")
    }

    func testAVideoDeletedBeforeItClosedLeavesNoEntry() async throws {
        let encoding = MeetingVideoEncoding(size: .init(width: 1280, height: 720), quality: .p720)
        let writer = try MeetingWindowMovieWriter(directory: folder, origin: origin, encoding: encoding)
        try writer.append(try image(), at: origin + CMTime(value: 1, timescale: 1))
        for file in [MeetingWindowMovie.url(in: folder), MeetingWindowMovie.index(in: folder)] { try FileManager.default.removeItem(at: file) }
        let status = await writer.finish(at: origin + CMTime(value: 2, timescale: 1), reason: .completed)
        XCTAssertEqual(status, .storage)
        XCTAssertFalse(FileManager.default.fileExists(atPath: MeetingWindowMovie.index(in: folder).path))
    }

    func testPreflightRefusalAndCancellationDoNotOpenAFileOrSwitchWindows() async throws {
        for reason in [Status.storage, .profile, .permission, .interrupted] {
            let source = Source(), input = MeetingWindowVideoInput()
            if reason == .permission { source.refuse(.permission) }
            if reason == .interrupted { input.stop(.interrupted) }
            var result: Status?
            let capture = MeetingWindowVideoCapture(
                input: input,
                directory: folder,
                origin: origin,
                source: source,
                quality: { .p720 },
                admitted: { reason != .profile },
                storage: {
                    if reason == .storage { throw Status.storage }
                    return false
                },
                progress: { state, _ in result = state }
            )
            try await wait { result == reason }
            let final = await capture.finish()
            XCTAssertEqual(final, reason)
            XCTAssertEqual(source.started, reason == .permission)
            XCTAssertTrue(source.joined)
            XCTAssertFalse(FileManager.default.fileExists(atPath: MeetingWindowMovie.url(in: folder).path))
        }
    }

    /// The page of a call renames itself between the choice and the first frame. The video used to end there.
    func testVideoWaitsForTheChosenPageAndStartsWhenItReturnsOrTheUserAcceptsIt() async throws {
        for accepts in [false, true] {
            let directory = folder.appendingPathComponent(accepts ? "accepted" : "returned")
            try FileManager.default.createDirectory(at: directory.appendingPathComponent("tracks"), withIntermediateDirectories: true)
            let source = Source(), input = MeetingWindowVideoInput()
            let clock = Clock(origin + CMTime(value: 1, timescale: 1))
            source.refuse(.waiting)
            var states: [Status] = []
            let capture = MeetingWindowVideoCapture(
                input: input,
                directory: directory,
                origin: origin,
                source: source,
                quality: { .p720 },
                admitted: { true },
                storage: { false },
                now: { clock.now },
                progress: { state, _ in states.append(state) }
            )
            try await wait { source.attempts > 1 }
            XCTAssertEqual(states, [.starting, .waiting], "Waiting is reported once")
            XCTAssertNil(input.end)
            XCTAssertFalse(FileManager.default.fileExists(atPath: MeetingWindowMovie.url(in: directory).path))
            if accepts { input.acceptCurrentTitle() } else { source.allow() }
            try await wait { source.verified > 0 }
            input.offer(try image(), at: origin + CMTime(value: 2, timescale: 1))
            try await wait { states.last == .recording }
            let final = await capture.finish()
            XCTAssertEqual(final, .completed)
            XCTAssertEqual(try XCTUnwrap(MeetingWindowMovie.read(in: directory)).startSeconds, 2, accuracy: 0.001)
        }
    }

    func testStopWhileWaitingLeavesNoMovie() async throws {
        let source = Source(), input = MeetingWindowVideoInput()
        source.refuse(.waiting)
        var result: Status?
        let capture = MeetingWindowVideoCapture(
            input: input,
            directory: folder,
            origin: origin,
            source: source,
            quality: { .p720 },
            admitted: { true },
            storage: { false },
            progress: { state, _ in result = state }
        )
        try await wait { result == .waiting }
        let final = await capture.finish()
        XCTAssertEqual(final, .unavailable)
        XCTAssertTrue(source.joined)
        XCTAssertFalse(FileManager.default.fileExists(atPath: MeetingWindowMovie.url(in: folder).path))
    }

    /// A disk that does not answer keeps the video open. The meeting goes on without it, and the video still ends later.
    func testMeetingDoesNotWaitForeverForItsVideoToClose() async throws {
        let source = Source(), input = MeetingWindowVideoInput()
        let (asked, ask) = AsyncStream.makeStream(of: Void.self), (answer, reply) = AsyncStream.makeStream(of: Void.self)
        var last: Status?
        let capture = MeetingWindowVideoCapture(
            input: input,
            directory: folder,
            origin: origin,
            source: source,
            quality: { .p720 },
            admitted: { true },
            storage: {
                ask.yield()
                for await _ in answer { break }
                return false
            },
            progress: { state, _ in last = state }
        )
        for await _ in asked { break }
        let status = await capture.finish(within: 0.1)
        XCTAssertEqual(status, .interrupted)
        XCTAssertEqual(input.end?.0, .completed, "Nothing more is recorded")
        XCTAssertEqual(last, .starting, "The video itself has not ended")
        reply.finish()
        _ = await capture.finish()
        XCTAssertNotEqual(last, .starting)
    }

    /// Another tab holds the picture. Neither its frames nor one still queued when the page returns get in.
    func testAnotherTabHoldsThePictureAndNeverEntersTheMovie() async throws {
        let source = Source(), input = MeetingWindowVideoInput()
        func at(_ seconds: Double) -> CMTime { origin + CMTime(seconds: seconds, preferredTimescale: 600) }
        let clock = Clock(at(1))
        var result: Status?
        var storageChecks = 0
        let capture = MeetingWindowVideoCapture(
            input: input,
            directory: folder,
            origin: origin,
            source: source,
            quality: { .p720 },
            admitted: { true },
            storage: { await MainActor.run { storageChecks += 1 }; return false },
            now: { clock.now },
            progress: { state, _ in result = state }
        )
        input.offer(try image(), at: at(1))
        try await wait { result == .recording }
        source.refuse(.waiting)
        clock.set(at(2.5))
        input.offer(try image(210), at: at(2.5))
        try await wait { result == .waiting }
        XCTAssertNil(input.end, "The chosen window is still there")
        // The storage check every five seconds must not report a recording during the hold.
        let before = storageChecks
        clock.set(at(8))
        input.offer(try image(210), at: at(8))
        try await wait { storageChecks > before }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(result, .waiting)
        clock.set(at(9))
        source.allow()
        input.offer(try image(210), at: at(8.9))
        try await wait { result == .recording }
        XCTAssertEqual(source.restarted, 1, "A still page sends its picture only to a new stream")
        // Still queued from the other tab.
        input.offer(try image(210), at: at(8.95))
        clock.set(at(10.5))
        let checks = source.verified
        input.offer(try image(), at: at(10.5))
        try await wait { source.verified > checks }
        clock.set(at(11))
        input.stop(.completed, at: at(11))
        let final = await capture.finish()
        XCTAssertEqual(final, .completed)
        let pictures = try await decodeLevels(in: folder)
        XCTAssertGreaterThanOrEqual(pictures.count, 2)
        for level in pictures { XCTAssertEqual(level, 40, accuracy: 10) }
    }

    private func decodeLevels(in folder: URL) async throws -> [Int] {
        let asset = AVURLAsset(url: MeetingWindowMovie.url(in: folder))
        let video = try await asset.loadTracks(withMediaType: .video)
        let reader = try AVAssetReader(asset: asset)
        let format = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        let output = AVAssetReaderTrackOutput(track: try XCTUnwrap(video.first), outputSettings: format)
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var pictures: [Int] = []
        while let sample = output.copyNextSampleBuffer() {
            guard let frame = sample.imageBuffer else { continue }
            CVPixelBufferLockBaseAddress(frame, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(frame)).assumingMemoryBound(to: UInt8.self)
            pictures.append(Int(base[CVPixelBufferGetBytesPerRow(frame) * 360 + 4 * 640]))
        }
        XCTAssertEqual(reader.status, .completed)
        return pictures
    }

    func testFrameFromAnotherPageCannotEnterTheMovieDuringStorageWait() async throws {
        try await checkStorageWait(otherPageAtArrival: true)
    }

    func testReplacingThePendingFrameCannotEraseAWindowChange() async throws {
        try await checkStorageWait(otherPageAtArrival: false)
    }

    func testPauseDuringStorageWaitPreventsRestartOrNewPictures() async throws {
        try await checkStorageWait(otherPageAtArrival: true, pause: true)
    }

    private func checkStorageWait(otherPageAtArrival: Bool, pause: Bool = false) async throws {
        let source = Source(), input = MeetingWindowVideoInput()
        func at(_ seconds: Double) -> CMTime { origin + CMTime(seconds: seconds, preferredTimescale: 600) }
        let clock = Clock(at(1))
        let checks = OSAllocatedUnfairLock(initialState: 0)
        let delay = AsyncStream<Void>.makeStream()
        defer { delay.continuation.finish() }
        var states: [Status] = []
        let capture = MeetingWindowVideoCapture(
            input: input,
            directory: folder,
            origin: origin,
            source: source,
            quality: { .p720 },
            admitted: { true },
            storage: {
                let index = checks.withLock { value in value += 1; return value }
                if index == 2 { for await _ in delay.stream { break } }
                return false
            },
            now: { clock.now },
            progress: { state, _ in states.append(state) }
        )
        input.offer(try image(), at: at(1), from: source)
        try await wait { states.last == .recording }
        // Delay the consumer while a different page is visible, either at the
        // first callback or only in a later frame replaced before the read.
        if otherPageAtArrival { source.refuse(.waiting) }
        clock.set(at(7))
        input.offer(try image(otherPageAtArrival ? 210 : 40), at: at(7), from: source)
        try await wait { checks.withLock { $0 >= 2 } }
        if !otherPageAtArrival {
            source.refuse(.waiting)
            input.offer(try image(210), at: at(7.1), from: source)
        }
        source.allow()
        // A stale frame may arrive after the title returns but before the stream restarts.
        input.offer(try image(210), at: at(7.5), from: source)
        clock.set(at(8))
        if pause { input.stop(.paused, at: at(8)) }
        delay.continuation.finish()
        if !pause {
            try await wait { states.contains(.waiting) && states.last == .recording && source.restarted == 1 }
            // Two distinct checkpoints ensure the writer consumed the new picture before Stop.
            clock.set(at(14))
            input.offer(try image(110), at: at(14), from: source)
            try await wait { checks.withLock { $0 >= 3 } }
            clock.set(at(20))
            input.offer(nil, at: at(20))
            try await wait { checks.withLock { $0 >= 4 } }
            input.stop(.completed, at: at(21))
        }
        let final = await capture.finish()
        XCTAssertEqual(final, pause ? .paused : .completed)
        XCTAssertEqual(source.restarted, pause ? 0 : 1)
        XCTAssertTrue(source.joined)
        let levels = try await decodeLevels(in: folder)
        XCTAssertTrue(levels.contains { abs($0 - 40) < 12 })
        XCTAssertEqual(levels.contains { abs($0 - 110) < 12 }, !pause)
        XCTAssertFalse(levels.contains { $0 > 150 }, "A held frame reached the MOV")
    }

    /// No capture permission or real window is used. A timer must catch a missing
    /// selection even when the stream has never supplied a picture.
    func testWindowTitleMonitorAttachesBeforeInputAndRetiresWithEachStream() async throws {
        for selection: MeetingVideoWindow.ScreenSelection? in [nil, .window(startedMicros: 1)] {
            let window = MeetingVideoWindow(
                id: .max,
                processID: -1,
                bundleID: "invalid.fixture",
                application: "Fixture",
                title: "Call",
                generation: UUID(),
                screenSelection: selection
            )
            let source = MeetingWindowScreenSource(window: window)
            addTeardownBlock { await source.stop() }
            let old = SCStream(filter: SCContentFilter(), configuration: SCStreamConfiguration(), delegate: source)
            let first = MeetingWindowVideoInput()
            try source.attach(old, to: first)
            try await wait { first.holdRevision == 1 }
            let next = SCStream(filter: SCContentFilter(), configuration: SCStreamConfiguration(), delegate: source)
            let replacement = MeetingWindowVideoInput()
            XCTAssertThrowsError(try source.attach(next, to: replacement)) { error in
                XCTAssertEqual(error as? Status, .interrupted)
            }
            await source.stop()
            try source.attach(next, to: replacement)
            try await wait { replacement.holdRevision == 1 }
            source.stream(old, didStopWithError: Status.interrupted)
            XCTAssertNil(replacement.end, "Only the new stream owns the recording")
            XCTAssertNil(first.end)
            await source.stop()
            await source.stop()
            first.stop(.completed)
            replacement.stop(.completed)
        }
    }

    func testDisplayRecordingDoesNotWaitForAWindowTitle() async throws {
        let display = MeetingVideoWindow.Display(
            id: 9,
            bounds: .init(rect: CGRect(x: 0, y: 0, width: 1280, height: 720)),
            rotation: 0,
            serial: 1
        )
        let window = MeetingVideoWindow(
            id: .max,
            processID: -1,
            bundleID: "",
            application: "",
            title: "",
            generation: UUID(),
            screenSelection: .display(display)
        )
        let source = MeetingWindowScreenSource(window: window)
        addTeardownBlock { await source.stop() }
        let stream = SCStream(filter: SCContentFilter(), configuration: SCStreamConfiguration(), delegate: source)
        let input = MeetingWindowVideoInput()
        try source.attach(stream, to: input)
        try await Task.sleep(for: .milliseconds(100))
        await source.stop()
        XCTAssertEqual(input.holdRevision, 0)
        XCTAssertNil(input.end)
        input.stop(.completed)
    }

    func testWindowPicturesWaitForTwoSeparateReadingsAndKeepTheirOriginalTime() async throws {
        let source = Source(), input = MeetingWindowVideoInput()
        var check = MeetingWindowFrameCheck()
        let first = try image(40), second = try image(80)
        func at(_ ms: Int64) -> CMTime { origin + CMTime(value: ms, timescale: 1000) }
        check.observe(allowed: true, at: at(5), input: input, source: source, pixels: first, pts: at(3))
        check.observe(allowed: true, at: at(20), input: input, source: source)
        check.observe(allowed: true, at: at(23), input: input, source: source, pixels: second, pts: at(19))
        check.observe(allowed: true, at: at(24), input: input, source: source)
        check.observe(allowed: true, at: at(40), input: input, source: source)
        XCTAssertEqual(source.verified, 0)
        check.observe(allowed: true, at: at(60), input: input, source: source)
        XCTAssertEqual(source.verified, 1)
        input.stop(.completed)
        var frames = input.frames.makeAsyncIterator()
        let received = await frames.next()
        XCTAssertTrue(received?.pixels === second)
        XCTAssertEqual(received?.time, at(19))
    }

    func testMissedTitleReadOrChangeEvictsAnOfferedSlideAndTheUnconfirmedPicture() async throws {
        for missed in [false, true] {
            let source = Source(), input = MeetingWindowVideoInput()
            var check = MeetingWindowFrameCheck()
            func at(_ ms: Int64) -> CMTime { origin + CMTime(value: ms, timescale: 1000) }
            input.offer(try image(), at: origin)
            check.observe(allowed: true, at: at(10), input: input, source: source, pixels: try image(210), pts: at(8))
            check.observe(allowed: missed, at: at(missed ? 75 : 30), input: input, source: source)
            XCTAssertEqual(input.holdRevision, missed ? 0 : 1)
            check.observe(allowed: true, at: at(90), input: input, source: source, pixels: try image(210), pts: at(18))
            check.observe(allowed: true, at: at(110), input: input, source: source)
            check.observe(allowed: true, at: at(130), input: input, source: source)
            if missed {
                for time in stride(from: Int64(150), through: 450, by: 20) {
                    check.observe(allowed: true, at: at(time), input: input, source: source)
                }
                XCTAssertEqual(input.holdRevision, 1, "Request a fresh picture when the missing one was a still slide")
            }
            input.stop(.completed)
            var iterator = input.frames.makeAsyncIterator()
            let received = await iterator.next()
            XCTAssertNotNil(received)
            XCTAssertNil(received?.pixels)
            XCTAssertEqual(source.verified, 0)
        }
    }

    func testAReadingGapWhileReturningFromAnotherTitleRestartsTheStabilityInterval() {
        let input = MeetingWindowVideoInput(), source = Source()
        var check = MeetingWindowFrameCheck()
        func at(_ ms: Int64) -> CMTime { origin + CMTime(value: ms, timescale: 1000) }
        check.observe(allowed: false, at: origin, input: input, source: source)
        check.observe(allowed: true, at: at(20), input: input, source: source)
        XCTAssertEqual(input.holdRevision, 1)
        check.observe(allowed: true, at: at(250), input: input, source: source)
        XCTAssertEqual(input.holdRevision, 2)
        check.observe(allowed: true, at: at(270), input: input, source: source)
        XCTAssertEqual(input.holdRevision, 2)
        input.stop(.completed)
    }

    /// The only missing input is title timer ticks. Model an instantaneous stream
    /// replacement once 300 ms of uninterrupted readings are available again.
    func testBusyWindowWritesFreshMotionWithoutWaitingForAStreamRestart() async throws {
        let pictures = try [image(40), image(110)]
        for run in 1...5 {
            let directory = folder.appendingPathComponent("motion-\(run)")
            try FileManager.default.createDirectory(at: directory.appendingPathComponent("tracks"), withIntermediateDirectories: true)
            let source = Source(), input = MeetingWindowVideoInput()
            defer { input.stop(.completed) }
            var check = MeetingWindowFrameCheck()
            var frames = input.frames.makeAsyncIterator()
            let encoding = MeetingVideoEncoding(size: CGSize(width: 1280, height: 720), quality: .p720, screenRecording: true)
            let writer = try MeetingWindowMovieWriter(directory: directory, origin: origin, encoding: encoding)
            let encoder = try XCTUnwrap(Mirror(reflecting: writer).descendant("input") as? AVAssetWriterInput)
            func at(_ ms: Int) -> CMTime { origin + CMTime(value: Int64(ms), timescale: 1000) }
            for ms in stride(from: 0, through: 3160, by: 10) {
                // Six missed confirmations, then alternating clean and late frames.
                if (300..<900).contains(ms) {
                    if ms % 50 != 0 { continue }
                } else if ms % 20 != 0 || ((900..<2500).contains(ms) && ms % 200 >= 160) {
                    continue
                }
                if ms == 2900, input.holdRevision > 0 { check = MeetingWindowFrameCheck() }
                let before = source.verified
                let image = ms % 100 == 0 ? pictures[ms / 100 % 2] : nil
                check.observe(allowed: true, at: at(ms), input: input, source: source, pixels: image, pts: at(ms))
                guard source.verified > before else { continue }
                let next = await frames.next()
                let frame = try XCTUnwrap(next)
                if before > 0 { try await wait { encoder.isReadyForMoreMediaData } }
                try writer.append(frame.pixels, at: frame.time)
            }
            let status = await writer.finish(at: at(3200), reason: .completed)
            XCTAssertEqual(status, .completed)
            let asset = AVURLAsset(url: MeetingWindowMovie.url(in: directory))
            let tracks = try await asset.loadTracks(withMediaType: .video)
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: try XCTUnwrap(tracks.first), outputSettings: nil)
            reader.add(output)
            XCTAssertTrue(reader.startReading())
            var times: [Int] = []
            while let sample = output.copyNextSampleBuffer() {
                if sample.numSamples > 0 { times.append(Int((sample.presentationTimeStamp.seconds * 1000).rounded())) }
            }
            XCTAssertEqual(reader.status, .completed)
            let longest = try XCTUnwrap(zip(times, times.dropFirst()).map { $1 - $0 }.max())
            XCTAssertEqual(writer.frameCount, times.count)
            XCTAssertEqual(writer.longestGap.seconds * 1000, Double(longest), accuracy: 0.01)
            print("video-stall run=\(run) frames=\(times.count) longest_ms=\(longest) holds=\(input.holdRevision)")
            XCTAssertEqual(input.holdRevision, 0)
            XCTAssertEqual(longest, 900)
            XCTAssertEqual(times.count, 17)
        }
    }

    func testLateReadingsCannotTurnMotionIntoAStillSlideOrAuthorizeBlindPixels() async throws {
        let blind = try image(210), fresh = try image(110)
        func at(_ ms: Int) -> CMTime { origin + CMTime(value: Int64(ms), timescale: 1000) }
        for gap in [50, 100, 300, 1000] {
            for count in [1, 10] {
                let input = MeetingWindowVideoInput(), source = Source()
                var check = MeetingWindowFrameCheck()
                var ms = 0
                for _ in 0..<count {
                    check.observe(allowed: true, at: at(ms), input: input, source: source, pixels: blind, pts: at(ms))
                    ms += gap
                    check.observe(allowed: true, at: at(ms), input: input, source: source)
                    // A callback from the gap can arrive after the chosen title returns.
                    check.observe(allowed: true, at: at(ms + 10), input: input, source: source, pixels: blind, pts: at(ms - 1))
                    ms += 30
                }
                XCTAssertEqual(source.verified, 0)
                XCTAssertFalse(input.hasPendingPicture)
                check.observe(allowed: true, at: at(ms), input: input, source: source, pixels: fresh, pts: at(ms))
                for offset in [20, 40] { check.observe(allowed: true, at: at(ms + offset), input: input, source: source) }
                XCTAssertEqual(input.holdRevision, 0)
                input.stop(.completed)
                var reader = input.frames.makeAsyncIterator()
                let approved = await reader.next()
                XCTAssertTrue(approved?.pixels === fresh)
                XCTAssertEqual(approved?.time, at(ms))
            }
        }
    }

    func testLostStillNeedsObservedSilenceAndOnlyAFreshPictureCanReplaceIt() throws {
        let slide = try image(210)
        func at(_ ms: Int) -> CMTime { origin + CMTime(value: Int64(ms), timescale: 1000) }
        for gap in [50, 100, 300, 1000] {
            for count in [1, 10] {
                let input = MeetingWindowVideoInput(), source = Source()
                var check = MeetingWindowFrameCheck()
                check.observe(allowed: true, at: origin, input: input, source: source, pixels: slide, pts: origin)
                for step in 1...count {
                    check.observe(allowed: true, at: at(step * gap), input: input, source: source)
                }
                for ms in stride(from: 20, through: 340, by: 20) {
                    check.observe(allowed: true, at: at(count * gap + ms), input: input, source: source)
                }
                XCTAssertEqual(input.holdRevision, 0)
                check.observe(allowed: true, at: at(count * gap + 360), input: input, source: source)
                XCTAssertEqual(input.holdRevision, 1)
                XCTAssertEqual(source.verified, 0)
                input.stop(.completed)
            }
        }
    }

    func testTitleChangeOrStopDuringLateReadingsCannotReleaseThePendingPicture() throws {
        let slide = try image(210)
        func at(_ ms: Int) -> CMTime { origin + CMTime(value: Int64(ms), timescale: 1000) }
        for gap in [50, 100, 300, 1000] {
            for stop in [true, false] {
                let input = MeetingWindowVideoInput(), source = Source()
                var check = MeetingWindowFrameCheck()
                check.observe(allowed: true, at: origin, input: input, source: source, pixels: slide, pts: origin)
                if stop { input.stop(.completed, at: at(gap / 2)) }
                check.observe(allowed: false, at: at(gap), input: input, source: source)
                check.observe(allowed: true, at: at(gap + 20), input: input, source: source, pixels: slide, pts: at(gap - 1))
                for ms in stride(from: 40, through: 400, by: 20) {
                    check.observe(allowed: true, at: at(gap + ms), input: input, source: source)
                }
                XCTAssertEqual(input.holdRevision, stop ? 0 : 1)
                XCTAssertEqual(source.verified, 0)
                input.stop(.completed)
            }
        }
    }

    func testSlowWindowCheckDropsOnlyUnverifiedPicturesWhenFreshOnesFollow() async throws {
        let input = MeetingWindowVideoInput(), source = Source()
        var check = MeetingWindowFrameCheck()
        func at(_ ms: Int64) -> CMTime { origin + CMTime(value: ms, timescale: 1000) }
        let approved = try image(110)
        check.observe(allowed: true, at: at(0), input: input, source: source)
        check.observe(allowed: true, at: at(90), input: input, source: source)
        XCTAssertEqual(input.holdRevision, 0, "A slow query alone must not stall a stable window")
        check.observe(allowed: true, at: at(110), input: input, source: source, pixels: try image(210), pts: at(80))
        check.observe(allowed: true, at: at(130), input: input, source: source)
        check.observe(allowed: true, at: at(150), input: input, source: source)
        XCTAssertEqual(source.verified, 0, "Never admit a late callback from a blind interval")
        check.observe(allowed: true, at: at(170), input: input, source: source, pixels: approved, pts: at(155))
        check.observe(allowed: true, at: at(190), input: input, source: source)
        check.observe(allowed: true, at: at(210), input: input, source: source)
        check.observe(allowed: true, at: at(700), input: input, source: source)
        XCTAssertEqual(input.holdRevision, 0)
        input.stop(.completed)
        var reader = input.frames.makeAsyncIterator()
        let actual = await reader.next()
        XCTAssertTrue(actual?.pixels === approved)
        XCTAssertEqual(actual?.time, at(155))
    }

    func testHeartbeatCannotMoveTheMoviePastTheOnlyPictureAwaitingConfirmation() async throws {
        let source = Source(), input = MeetingWindowVideoInput()
        func at(_ ms: Int64) -> CMTime { origin + CMTime(value: ms, timescale: 1000) }
        let clock = Clock(origin)
        var recording = false
        var checked = 0
        let capture = MeetingWindowVideoCapture(
            input: input,
            directory: folder,
            origin: origin,
            source: source,
            quality: { .p720 },
            admitted: { true },
            storage: { await MainActor.run { checked += 1 }; return false },
            now: { clock.now },
            progress: { state, _ in recording = state == .recording }
        )
        input.offer(try image(40), at: origin, from: source)
        try await wait { recording }
        var check = MeetingWindowFrameCheck()
        check.observe(allowed: true, at: at(1990), input: input, source: source, pixels: try image(110), pts: at(1990))
        // If this heartbeat reaches the writer, it repeats the first slide at
        // 2 seconds. The only new picture then has a timestamp in the past.
        clock.set(at(2000))
        input.offer(nil, at: at(2000))
        try await Task.sleep(for: .milliseconds(50))
        check.observe(allowed: true, at: at(2010), input: input, source: source)
        check.observe(allowed: true, at: at(2030), input: input, source: source)
        clock.set(at(7000))
        input.offer(nil, at: at(7000))
        try await wait { checked >= 2 }
        clock.set(at(13000))
        input.offer(nil, at: at(13000))
        try await wait { checked >= 3 }
        input.stop(.completed, at: at(13100))
        let final = await capture.finish()
        XCTAssertEqual(final, .completed)
        let levels = try await decodeLevels(in: folder)
        XCTAssertTrue(levels.contains { abs($0 - 40) < 12 })
        XCTAssertTrue(levels.contains { abs($0 - 110) < 12 }, "A still slide can arrive only once")
    }

    func testRetiredOrStoppedWindowCheckDropsItsUnconfirmedTail() throws {
        for stopped in [false, true] {
            let source = Source(), input = MeetingWindowVideoInput()
            var check = MeetingWindowFrameCheck()
            func at(_ ms: Int64) -> CMTime { origin + CMTime(value: ms, timescale: 1000) }
            check.observe(allowed: true, at: origin, input: input, source: source, pixels: try image(210), pts: origin)
            check.observe(allowed: true, at: at(20), input: input, source: source)
            if stopped { input.stop(.completed) }
            check.observe(allowed: true, at: at(40), input: input, source: source) { stopped }
            check.observe(allowed: false, at: at(45), input: input, source: source) { stopped }
            XCTAssertEqual(input.holdRevision, 0)
            XCTAssertEqual(source.verified, 0)
            input.stop(.completed)
        }
    }

    func testARepeatAlreadyWaitingForStorageCannotOvertakeALateSingleSlide() async throws {
        let source = Source(), input = MeetingWindowVideoInput()
        func at(_ ms: Int64) -> CMTime { origin + CMTime(value: ms, timescale: 1000) }
        let clock = Clock(origin)
        let delay = AsyncStream<Void>.makeStream()
        defer { delay.continuation.finish() }
        let checks = OSAllocatedUnfairLock(initialState: 0)
        var recording = false
        let capture = MeetingWindowVideoCapture(
            input: input,
            directory: folder,
            origin: origin,
            source: source,
            quality: { .p720 },
            admitted: { true },
            storage: {
                let index = checks.withLock { value in value += 1; return value }
                if index == 2 { for await _ in delay.stream { break } }
                return false
            },
            now: { clock.now },
            progress: { state, _ in recording = state == .recording }
        )
        input.offer(try image(40), at: origin, from: source)
        try await wait { recording }
        clock.set(at(6000))
        input.offer(nil, at: at(6000))
        try await wait { checks.withLock { $0 >= 2 } }
        var check = MeetingWindowFrameCheck()
        check.observe(allowed: true, at: at(6010), input: input, source: source, pixels: try image(110), pts: at(5990))
        check.observe(allowed: true, at: at(6030), input: input, source: source)
        check.observe(allowed: true, at: at(6050), input: input, source: source)
        clock.set(at(12000))
        delay.continuation.finish()
        try await wait { checks.withLock { $0 >= 3 } }
        clock.set(at(18000))
        input.offer(nil, at: at(18000))
        try await wait { checks.withLock { $0 >= 4 } }
        input.stop(.completed, at: at(18100))
        let final = await capture.finish()
        XCTAssertEqual(final, .completed)
        let levels = try await decodeLevels(in: folder)
        XCTAssertTrue(levels.contains { abs($0 - 110) < 12 }, "The late slide was the last picture")
    }

    func testSwitchBetweenFramesAndDelayedPictureStayOutOfTheSavedMovie() async throws {
        let source = Source(), input = MeetingWindowVideoInput()
        func at(_ ms: Int64) -> CMTime { origin + CMTime(value: ms, timescale: 1000) }
        let clock = Clock(at(100))
        var status: Status?
        var checked = 0
        let capture = MeetingWindowVideoCapture(
            input: input,
            directory: folder,
            origin: origin,
            source: source,
            quality: { .p720 },
            admitted: { true },
            storage: { await MainActor.run { checked += 1 }; return false },
            now: { clock.now },
            progress: { state, _ in status = state }
        )
        var check = MeetingWindowFrameCheck()
        func post(_ value: Int32, _ ms: Int64) throws {
            check.observe(allowed: true, at: at(ms), input: input, source: source, pixels: try image(value), pts: at(ms))
            for offset: Int64 in [20, 40] { check.observe(allowed: true, at: at(ms + offset), input: input, source: source) }
        }
        try post(40, 100)
        try await wait { status == .recording }
        clock.set(at(170))
        check.observe(allowed: false, at: at(160), input: input, source: source)
        try await wait { status == .waiting }
        // The other tab has already gone by the time its first callback arrives.
        clock.set(at(300))
        try post(210, 300)
        try await wait { status == .recording && source.restarted == 1 }
        check = MeetingWindowFrameCheck()
        clock.set(at(6100))
        try post(110, 6100)
        try await wait { checked >= 2 }
        clock.set(at(12100))
        input.offer(nil, at: at(12100))
        try await wait { checked >= 3 }
        input.stop(.completed, at: at(13000))
        let final = await capture.finish()
        XCTAssertEqual(final, .completed)
        let levels = try await decodeLevels(in: folder)
        XCTAssertTrue(levels.contains { abs($0 - 40) < 12 })
        XCTAssertTrue(levels.contains { abs($0 - 110) < 12 })
        XCTAssertFalse(levels.contains { $0 > 150 })
    }

    func testRetiredStreamCannotHoldTheCurrentPageOrStopItsInput() async throws {
        let source = Source(), input = MeetingWindowVideoInput()
        let first = try image()
        input.offer(first, at: origin, from: source)
        for reason in [Status.waiting, .windowChanged, .permission] {
            source.refuse(reason)
            input.offer(try image(210), at: origin, from: source) { false }
        }
        XCTAssertNil(input.end)
        XCTAssertEqual(input.holdRevision, 0)
        var stream = input.frames.makeAsyncIterator()
        let result = await stream.next()
        XCTAssertTrue(result?.pixels === first)
        input.stop(.completed)
    }

    func testWindowRowChecksVisibilityBeforeTitleOnlyAtStartup() {
        let source = MeetingWindowScreenSource(window: MeetingVideoWindow(
            id: 1, processID: 33, bundleID: "test.browser", application: "Browser", title: "Call", generation: UUID()
        ))
        let visible = kCGWindowIsOnscreen as String, title = kCGWindowName as String
        func check(_ row: [String: Any]?, starting: Bool = true, error: Status? = nil,
                   reason: String? = nil, line: UInt = #line) {
            let lines = OSAllocatedUnfairLock<[String]>(initialState: [])
            let log = MeetingWindowVideoLog(target: .window) { message in lines.withLock { $0.append(message) } }
            do {
                try source.verifyWindowRow(row, requireVisible: starting, log: log)
                XCTAssertNil(error, line: line)
            } catch let failure {
                XCTAssertEqual(failure as? Status, error, line: line)
                XCTAssertNotNil(error, line: line)
            }
            let expected = reason.map { ["Meeting window_video target=window reason=" + $0] } ?? []
            XCTAssertEqual(lines.withLock { $0 }, expected, line: line)
        }
        check(nil, error: .windowChanged)
        check(nil, starting: false, error: .windowChanged)
        check([title: "Call"], error: .waiting, reason: "windowHidden")
        check([visible: false, title: "Mail"], error: .waiting, reason: "windowHidden")
        check([visible: false, title: "Mail"], starting: false, error: .waiting, reason: "titleDiffers")
        check([visible: false, title: "Call"], starting: false)
        check([visible: true], error: .waiting, reason: "windowHidden")
        check([visible: true, title: ""], error: .waiting, reason: "windowHidden")
        check([visible: true, title: "Call (2)"], error: .waiting, reason: "titleDiffers")
        source.accept(title: "Call (2)")
        check([visible: true, title: "Call (2)"])
        check([visible: true, title: "Call"])
        check([visible: false, title: "Call (2)"], error: .waiting, reason: "windowHidden")
    }

    func testShareableWindowSnapshotChecksOwnerBeforeTitle() throws {
        func window(_ title: String, pid: Int32 = 33, bundle: String = "test.browser") -> MeetingVideoWindow {
            MeetingVideoWindow(id: 1, processID: pid, bundleID: bundle, application: "Browser", title: title, generation: UUID())
        }
        let source = MeetingWindowScreenSource(window: window("Call"))
        let lines = OSAllocatedUnfairLock<[String]>(initialState: [])
        let log = MeetingWindowVideoLog(target: .window) { message in lines.withLock { $0.append(message) } }
        for other in [window("Mail", pid: 34), window("Mail", bundle: "test.other")] {
            XCTAssertThrowsError(try source.verifySelectedWindow(other, log: log)) {
                XCTAssertEqual($0 as? Status, .windowChanged)
            }
        }
        try source.verifySelectedWindow(window("Call"), log: log)
        XCTAssertTrue(lines.withLock { $0.isEmpty })
        XCTAssertThrowsError(try source.verifySelectedWindow(window("Other"), log: log)) {
            XCTAssertEqual($0 as? Status, .waiting)
        }
        source.accept(title: "Other")
        try source.verifySelectedWindow(window("Other"), log: log)
        XCTAssertEqual(lines.withLock { $0 }, ["Meeting window_video target=window reason=titleDiffers"])
    }

    /// An impossible process identity fails before any window enumeration or capture.
    func testMissingProcessCannotStartOrVerifyAWindow() async {
        let source = MeetingWindowScreenSource(window: MeetingVideoWindow(
            id: .max, processID: -1, bundleID: "invalid.fixture", application: "Fixture", title: "Call",
            generation: UUID(), screenSelection: .window(startedMicros: 1)
        ))
        let input = MeetingWindowVideoInput()
        defer { input.stop(.completed) }
        let expected = CGPreflightScreenCaptureAccess() ? Status.windowChanged : .permission
        XCTAssertThrowsError(try source.verify()) { XCTAssertEqual($0 as? Status, expected) }
        do {
            _ = try await source.start(input, quality: .p720)
            XCTFail("A missing process cannot supply a video stream")
        } catch {
            XCTAssertEqual(error as? Status, expected)
        }
        XCTAssertEqual(input.holdRevision, 0)
        XCTAssertNil(input.end)
    }

    func testMissingWindowPictureWaitsWithoutEndingTheStream() {
        // Exercise the decision without a title timer that could independently log the same reason.
        let window = MeetingVideoWindow(
            id: 1, processID: 33, bundleID: "test.browser", application: "Browser", title: "Call",
            generation: UUID(), screenSelection: .window(startedMicros: 1)
        )
        let lines = OSAllocatedUnfairLock<[String]>(initialState: [])
        let log = MeetingWindowVideoLog(target: .window) { message in lines.withLock { $0.append(message) } }
        let input = MeetingWindowVideoInput(log: log)
        defer { input.stop(.completed) }
        MeetingWindowScreenSource(window: window).handleMissingPicture(input)
        XCTAssertNil(input.end)
        XCTAssertFalse(input.hasPendingPicture)
        XCTAssertEqual(lines.withLock { $0 }, ["Meeting window_video target=window reason=windowHidden"])
    }

    func testBlankAndSuspendedSamplesEndDisplayCapture() async throws {
        let display = MeetingVideoWindow.Display(
            id: 9, bounds: .init(rect: CGRect(x: 0, y: 0, width: 1280, height: 720)), rotation: 0, serial: 1
        )
        let window = MeetingVideoWindow(
            id: .max, processID: -1, bundleID: "", application: "", title: "",
            generation: UUID(), screenSelection: .display(display)
        )
        for status in [SCFrameStatus.blank, .suspended] {
            let sample = try VideoTestSystem.sample(nil, at: origin)
            let attachments = try XCTUnwrap(CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true)) as NSArray
            let info = try XCTUnwrap(attachments.firstObject as? NSMutableDictionary)
            info[SCStreamFrameInfo.status.rawValue] = status.rawValue
            let source = MeetingWindowScreenSource(window: window)
            let stream = SCStream(filter: SCContentFilter(), configuration: SCStreamConfiguration(), delegate: source)
            let input = MeetingWindowVideoInput()
            addTeardownBlock { await source.stop() }
            try source.attach(stream, to: input)
            source.stream(stream, didOutputSampleBuffer: sample, of: .screen)
            XCTAssertEqual(input.end?.0, .windowChanged)
            XCTAssertFalse(input.hasPendingPicture)
            await source.stop()
        }
    }

    func testAcceptedTitleCountsOnlyForExactlyThatPage() {
        let source = MeetingWindowScreenSource(window: MeetingVideoWindow(
            id: 1, processID: 33, bundleID: "test.browser", application: "Test", title: "Call", generation: UUID(),
            screenSelection: .window(startedMicros: 8)
        ))
        XCTAssertTrue(source.permits(title: "Call"))
        XCTAssertFalse(source.permits(title: "Call (2)"))
        source.accept(title: "Call (2)")
        XCTAssertTrue(source.permits(title: "Call (2)"))
        XCTAssertTrue(source.permits(title: "Call"))
        XCTAssertFalse(source.permits(title: "Mail"))
        for unavailable in ["", " \t\n"] {
            source.accept(title: unavailable)
            XCTAssertFalse(source.permits(title: unavailable))
            XCTAssertTrue(source.permits(title: "Call (2)"))
        }
    }

    func testWindowWaitReasonsAndSummaryRevealOnlyTimingAndCounts() throws {
        let lines = OSAllocatedUnfairLock<[String]>(initialState: [])
        let log = MeetingWindowVideoLog(target: .window) { line in lines.withLock { $0.append(line) } }
        let window = MeetingWindowScreenSource(window: MeetingVideoWindow(
            id: 1, processID: 33, bundleID: "test.browser", application: "Browser", title: "Call", generation: UUID()
        ))
        XCTAssertTrue(window.permitsObservedTitle("Call", log: log))
        XCTAssertFalse(window.permitsObservedTitle("Mail", log: log))
        XCTAssertFalse(window.permitsObservedTitle("Mail", log: log))
        XCTAssertFalse(window.permitsObservedTitle(nil, log: log))
        XCTAssertFalse(window.permitsObservedTitle("", log: log))
        let input = MeetingWindowVideoInput(log: log), source = Source()
        input.offer(try image(), at: origin, from: source)
        XCTAssertFalse(window.permitsObservedTitle(nil, log: log))
        var check = MeetingWindowFrameCheck()
        check.observe(allowed: true, at: origin, input: input, source: source, pixels: try image(), pts: origin)
        for ms in stride(from: Int64(100), through: 500, by: 20) {
            check.observe(allowed: true, at: origin + CMTime(value: ms, timescale: 1000), input: input, source: source)
        }
        input.stop(.completed)
        log.finish(nil)
        XCTAssertEqual(lines.withLock { $0 }, [
            "reason=titleDiffers", "reason=windowHidden", "reason=windowHidden", "reason=readingsLate",
            "frames=0 longestGapMs=0 latePictures=1"
        ].map { "Meeting window_video target=window " + $0 })
    }

    func testDiagnosticsNameTheStateOnceAndNeverTheWindow() {
        let lines = OSAllocatedUnfairLock<[String]>(initialState: [])
        let log = MeetingWindowVideoLog(target: .window) { line in lines.withLock { $0.append(line) } }
        for state in [Status.starting, .waiting, .waiting, .recording, .recording, .completed] { log.record(state) }
        XCTAssertEqual(lines.withLock { $0 }, ["starting", "waiting", "recording", "completed"].map {
            "Meeting window_video target=window state=\($0)"
        })
    }

    func testIndicatorOffersTheCurrentPageOnlyWhileWaitingAndShowsAMissingVideo() {
        let indicator = MeetingWindowVideoIndicator()
        let input = MeetingWindowVideoInput(), session = UUID()
        let accepted = OSAllocatedUnfairLock(initialState: 0)
        input.onTitleAccepted { accepted.withLock { $0 += 1 } }
        indicator.show(session: session, status: .recording, nearLimit: false, input: input)
        XCTAssertFalse(indicator.needsAttention)
        indicator.recordCurrentTitle(session: session)
        XCTAssertEqual(accepted.withLock { $0 }, 0)
        indicator.show(session: session, status: .waiting, nearLimit: false, input: input)
        XCTAssertTrue(indicator.active)
        XCTAssertTrue(indicator.needsAttention)
        indicator.recordCurrentTitle(session: UUID())
        XCTAssertEqual(accepted.withLock { $0 }, 0)
        indicator.recordCurrentTitle(session: session)
        XCTAssertEqual(accepted.withLock { $0 }, 1, "The title is read at the click")
        input.stop(.completed)
        indicator.recordCurrentTitle(session: session)
        XCTAssertEqual(accepted.withLock { $0 }, 1)
        for status in [Status.windowChanged, .restricted, .permission] {
            indicator.show(session: session, status: status, nearLimit: false, input: nil)
            XCTAssertTrue(indicator.needsAttention)
            XCTAssertFalse(indicator.active)
        }
        indicator.show(session: session, status: .completed, nearLimit: false, input: nil)
        XCTAssertFalse(indicator.needsAttention)
    }

    func testWindowLossPreservesProgressAndOnlyTheOriginalAudio() async throws {
        let source = Source(), input = MeetingWindowVideoInput()
        let stillTime = origin + CMTime(value: 2, timescale: 1)
        let audio = folder.appendingPathComponent("tracks/recording.mp4")
        let bytes = Data("synthetic".utf8)
        try bytes.write(to: audio)
        var result: Status?
        // Hold the consumer back until both producers have offered an item.
        // The MOV must begin at the real slide's PTS and decode its pixels.
        input.offer(try image(), at: origin + CMTime(value: 1, timescale: 1))
        input.offer(nil, at: stillTime)
        let capture = MeetingWindowVideoCapture(
            input: input,
            directory: folder,
            origin: origin,
            source: source,
            quality: { .p720 },
            admitted: { true },
            storage: { false },
            now: { stillTime },
            progress: { state, _ in result = state }
        )
        try await wait { source.started }
        try await wait { result == .recording }
        // Exercise a real still-frame repeat before attempting to substitute a light picture.
        let checks = source.verified
        input.offer(nil, at: stillTime)
        try await wait { source.verified > checks }
        source.refuse(.windowChanged)
        input.offer(try image(240), at: origin + CMTime(value: 3, timescale: 1))
        try await wait { result == .windowChanged }
        let final = await capture.finish()
        XCTAssertTrue(source.joined)
        XCTAssertEqual(final, .windowChanged)
        XCTAssertEqual(try Data(contentsOf: audio), bytes)
        let record = try XCTUnwrap(MeetingWindowMovie.read(in: folder))
        XCTAssertEqual(record.status, .windowChanged)
        XCTAssertEqual(record.startSeconds, 1)
        let asset = AVURLAsset(url: MeetingWindowMovie.url(in: folder))
        let video = try await asset.loadTracks(withMediaType: .video)
        let reader = try AVAssetReader(asset: asset)
        let format = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        let output = AVAssetReaderTrackOutput(track: try XCTUnwrap(video.first), outputSettings: format)
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        // A raw MOV reader also emits zero-sample edit markers. Check the actual
        // decoded pixels of every picture, including a repeat from the heartbeat.
        var times: [Double] = []
        while let sample = output.copyNextSampleBuffer() {
            guard let image = sample.imageBuffer else {
                XCTAssertEqual(sample.numSamples, 0)
                continue
            }
            times.append(sample.presentationTimeStamp.seconds)
            CVPixelBufferLockBaseAddress(image, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(image)).assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRow(image)
            for row in 0..<CVPixelBufferGetHeight(image) {
                let pixels = base.advanced(by: row * stride)
                for x in 0..<CVPixelBufferGetWidth(image) {
                    let offset = x * 4
                    guard (32...48).contains(pixels[offset]), (32...48).contains(pixels[offset + 1]),
                          (32...48).contains(pixels[offset + 2]) else {
                        return XCTFail("Unexpected picture at \(sample.presentationTimeStamp.seconds), pixel \(x), \(row)")
                    }
                }
            }
        }
        XCTAssertEqual(reader.status, .completed)
        XCTAssertEqual(times.first, 0)
        XCTAssertTrue(times.contains { abs($0 - 1) < 0.01 })
    }

    func testLossOfSpacePermissionProfileOrEncoderClosesOnlyTheVideoAndPreservesThePrefix() async throws {
        for reason in [Status.storage, .permission, .profile, .codec, .paused] {
            let directory = folder.appendingPathComponent(reason.rawValue)
            try FileManager.default.createDirectory(at: directory.appendingPathComponent("tracks"), withIntermediateDirectories: true)
            let source = Source(), input = MeetingWindowVideoInput()
            let began = origin
            let changed = OSAllocatedUnfairLock(initialState: false)
            var result: Status?
            let capture = MeetingWindowVideoCapture(
                input: input,
                directory: directory,
                origin: origin,
                source: source,
                quality: { .p720 },
                admitted: { reason != .profile || !changed.withLock { $0 } },
                storage: {
                    if reason == .storage, changed.withLock({ $0 }) { throw Status.storage }
                    return false
                },
                now: { began + CMTime(value: changed.withLock { $0 } ? 7 : 1, timescale: 1) },
                progress: { state, _ in result = state }
            )
            try await wait { source.started }
            input.offer(try image(), at: origin + CMTime(value: 1, timescale: 1))
            try await wait { result == .recording }
            if reason == .permission { source.refuse(.permission) }
            if reason == .paused { input.stop(.paused) }
            changed.withLock { $0 = true }
            input.offer(try image(200, width: reason == .codec ? 64 : 1280), at: origin + CMTime(value: 7, timescale: 1))
            try await wait { result == reason }
            let final = await capture.finish()
            XCTAssertEqual(final, reason)
            XCTAssertTrue(source.joined)
            let record = try XCTUnwrap(MeetingWindowMovie.read(in: directory))
            XCTAssertEqual(record.status, reason)
            XCTAssertLessThan(try XCTUnwrap(record.endSeconds), 3)
        }
    }

    func testSourceThroughSavedMovieToSharedPlayerPauseSeekAndProfileClose() async throws {
        let store = MeetingSessionStore(rootDirectory: folder)
        let session = try await MeetingWholeRecordingTests.recording(in: store)
        let directory = try await store.sessionDirectory(for: session.id)
        let source = Source(), input = MeetingWindowVideoInput()
        let indicator = MeetingWindowVideoIndicator()
        let capture = MeetingWindowVideoCapture(
            input: input,
            directory: directory,
            origin: origin,
            source: source,
            quality: { .p720 },
            admitted: { true },
            storage: { true },
            progress: { status, near in
                indicator.show(session: session.id, status: status, nearLimit: near, input: input)
            }
        )
        try await wait { source.started }
        input.offer(try image(), at: origin + CMTime(value: 1, timescale: 1))
        try await wait { indicator.status == .recording }
        XCTAssertTrue(indicator.nearLimit)
        indicator.stop(session: UUID())
        XCTAssertNil(input.end)
        for index in 6...25 {
            input.offer(try image(Int32(index) * 8), at: origin + CMTime(value: Int64(index), timescale: 5))
            try await Task.sleep(for: .milliseconds(25))
        }
        indicator.stop(session: session.id)
        let final = await capture.finish()
        XCTAssertEqual(final, .completed)
        XCTAssertTrue(source.joined)
        let record = try XCTUnwrap(MeetingWindowMovie.read(in: directory))
        XCTAssertEqual(record.startSeconds, 1)
        XCTAssertEqual(record.status, .completed)
        let playback = MeetingSegmentPlayback(store: store)
        defer { playback.stop() }
        let available = await playback.hasWindowVideo(in: session)
        XCTAssertTrue(available)
        playback.playWindowVideo(in: session, places: [])
        try await wait { playback.player != nil && playback.progress.isPlaying }
        let player = try XCTUnwrap(playback.player)
        XCTAssertTrue(playback.setPaused(true))
        XCTAssertEqual(playback.windowVideo, .completed)
        let item = try XCTUnwrap(player.currentItem)
        let media = try await item.asset.load(.tracks)
        XCTAssertEqual(media.filter { $0.mediaType == .audio }.count, 2)
        XCTAssertEqual(media.filter { $0.mediaType == .video }.count, 1)
        playback.seek(to: 3)
        try await wait { abs(player.currentTime().seconds - 3) < 0.02 && player.rate == 0 }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(player.rate, 0)
        XCTAssertEqual(player.currentTime().seconds, 3, accuracy: 0.02)
        XCTAssertTrue(playback.setPaused(false))
        XCTAssertTrue(playback.player === player)
        try await playback.prepareForPrivateProfileTransition()
        XCTAssertNil(player.currentItem)
        XCTAssertNil(playback.windowVideo)
        XCTAssertFalse(MeetingAudioReading.isActive(session.id))
    }

    func testInvalidSidecarOrSymlinkCannotSupplyMedia() async throws {
        let url = MeetingWindowMovie.index(in: folder)
        try Data(#"{"version":1,"startSeconds":3,"endSeconds":1,"status":"completed"}"#.utf8).write(to: url)
        XCTAssertNil(MeetingWindowMovie.read(in: folder))
        try FileManager.default.removeItem(at: url)
        let other = folder.appendingPathComponent("other.json")
        try Data(#"{"version":1,"startSeconds":1,"status":"recording"}"#.utf8).write(to: other)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: other)
        XCTAssertNil(MeetingWindowMovie.read(in: folder))
        let composition = AVMutableComposition()
        let status = await MeetingWindowMovie.attach(in: folder, to: composition, stretches: [])
        XCTAssertNil(status)
        XCTAssertTrue(composition.tracks.isEmpty)
    }
}
