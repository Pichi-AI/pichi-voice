import AVFoundation
@testable import FluidVoice_Debug
import XCTest

final class MeetingVideoEncoderTests: XCTestCase {
    private var directory = URL(fileURLWithPath: "/")

    override func setUpWithError() throws {
        self.directory = FileManager.default.temporaryDirectory.appendingPathComponent("meeting-video-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: self.directory.appendingPathComponent("tracks"), withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: self.directory) }

    // MARK: - Into the file

    func testDrawnPicturesKeepTheirColorsAndTimes() async throws {
        let colors: [VideoFrames.Color] = [(220, 40, 40), (40, 200, 40), (50, 60, 220), (230, 200, 40), (200, 200, 200)]
        let recording = Recording(self.directory)
        // Every second one is stored in another way and says so.
        for (index, color) in colors.enumerated() { try await recording.show(color, at: index * 2, isBT601: index % 2 == 1) }
        try recording.close(at: 10)

        let pictures = try await VideoFrames.pictures(recording.url)
        XCTAssertEqual(pictures.map { ($0.time.seconds * 1000).rounded() / 1000 }, [0, 0.4, 0.8, 1.2, 1.6])
        for (picture, color) in zip(pictures, colors) { Self.assertColor(picture, color) }
        let tracks = try await AVURLAsset(url: recording.url).loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let (size, formats) = try await track.load(.naturalSize, .formatDescriptions)
        XCTAssertEqual(size, CGSize(width: 1920, height: 1080))
        XCTAssertEqual(formats.count, 1)
        for (key, value) in VideoFrames.colorSpace {
            XCTAssertEqual(try CMFormatDescriptionGetExtension(XCTUnwrap(formats.first), extensionKey: key) as? String, value as String)
        }
    }

    func testPictureOfAnotherSizeIsNotStretched() async throws {
        let recording = Recording(self.directory)
        try await recording.show((200, 40, 40), at: 0)
        try await recording.show((40, 200, 40), at: 1, width: 960)
        try recording.close(at: 2)
        for (part, colors) in [(0.1, [(200, 40, 40), (0, 0, 0)]), (0.3, [(200, 40, 40), (40, 200, 40)])] as [(Double, [VideoFrames.Color])] {
            let pictures = try await VideoFrames.pictures(recording.url, atWidth: part)
            XCTAssertEqual(pictures.count, 2)
            for (picture, color) in zip(pictures, colors) { Self.assertColor(picture, color) }
        }
    }

    func testFileThatLostAFrameGetsAKeyFrame() async throws {
        let recording = Recording(self.directory)
        for index in 0..<3 { try await recording.show(at: index) }
        let frame = try XCTUnwrap(recording.frames.last)
        try recording.file.append(.init(data: Data(), time: MeetingVideoFileTests.time(2), isKey: false, format: frame.format))
        for index in 3..<7 { try await recording.show(at: index) }
        try recording.close(at: 7)
        let shown = try await recording.shown()
        XCTAssertEqual(shown.frames, [0, 1, 2, 4, 5, 6], "The one after the loss only tells that a key frame is needed")
        XCTAssertEqual(shown.keys, [0, 3])
    }

    func testFinishGivesOutEveryPictureAndTheNextOneStartsAgain() async throws {
        let recording = Recording(self.directory)
        try recording.encoder.finish()
        XCTAssertEqual(recording.sessions.count, 0, "No encoder before the first picture")
        for index in 0..<4 { XCTAssertTrue(try recording.encode(at: index)) }
        try recording.encoder.finish()
        XCTAssertEqual(recording.frames.count, 4)
        XCTAssertEqual(recording.sessions.map(\.isInvalidated), [true])
        try recording.file.interrupt(.paused, at: MeetingVideoFileTests.time(4))
        for index in 20..<22 { XCTAssertTrue(try recording.encode(at: index)) }
        try recording.close(at: 22)
        let shown = try await recording.shown()
        XCTAssertEqual(shown.frames, [0, 1, 2, 3, 20, 21])
        XCTAssertEqual(shown.keys, [0, 4])
        XCTAssertEqual(recording.sessions.map(\.isInvalidated), [true, true])
    }

    // MARK: - Failures

    func testFailureAtOnceIsThrownAndTheSameFileGoesOn() async throws {
        let recording = Recording(self.directory)
        recording.refuseSessions(1)
        XCTAssertThrowsError(try recording.encode(at: 0)) { XCTAssertEqual($0 as? MeetingVideoEncoder.Failure, .cannotStart(-12908)) }
        for index in 1..<3 { try await recording.show(at: index) }
        recording.sessions[0].refuse(-12902)
        XCTAssertThrowsError(try recording.encode(at: 3)) { XCTAssertEqual($0 as? MeetingVideoEncoder.Failure, .frameFailed(-12902)) }
        XCTAssertTrue(recording.sessions[0].isInvalidated)
        for index in 4..<6 { try await recording.show(at: index) }
        try recording.close(at: 6)
        let shown = try await recording.shown()
        XCTAssertEqual(shown.frames, [1, 2, 4, 5])
        XCTAssertEqual(shown.keys, [0, 2])
        XCTAssertEqual(recording.failures, [], "What was thrown is not told twice")
    }

    func testFailureInALateAnswerIsToldOnceAndTheSameFileGoesOn() async throws {
        let recording = Recording(self.directory)
        for index in 0..<2 { try await recording.show(at: index) }
        let session = recording.sessions[0]
        session.hold()
        for index in 2..<5 { XCTAssertTrue(try recording.encode(at: index)) }
        await session.waitForAnswers(3)
        session.answer(-12903)
        session.answer()
        session.answer(-12903)
        XCTAssertEqual(recording.failures, [.frameFailed(-12903)])
        XCTAssertEqual(recording.frames.count, 2, "Frames after the lost one cannot be shown without it")
        for index in 5..<7 { try await recording.show(at: index) }
        XCTAssertTrue(session.isInvalidated)
        try recording.close(at: 7)
        let shown = try await recording.shown()
        XCTAssertEqual(shown.frames, [0, 1, 5, 6])
        XCTAssertEqual(shown.keys, [0, 2])
        XCTAssertEqual(recording.failures.count, 1)
    }

    func testBrokenSystemEncoderIsReplaced() async throws {
        let recording = Recording(self.directory)
        try await recording.show(at: 0)
        recording.sessions[0].breakEncoder()
        try await recording.show(at: 1)
        XCTAssertEqual(recording.failures.count, 1)
        try await recording.show(at: 2)
        try recording.close(at: 3)
        let shown = try await recording.shown()
        XCTAssertEqual(shown.frames, [0, 2])
    }

    func testFailureWhileFinishingIsThrown() throws {
        let recording = Recording(self.directory, isScripted: true)
        XCTAssertTrue(try recording.encode(at: 0))
        recording.sessions[0].refuse(-12903)
        XCTAssertThrowsError(try recording.encoder.finish()) { XCTAssertEqual($0 as? MeetingVideoEncoder.Failure, .frameFailed(-12903)) }
        XCTAssertTrue(recording.sessions[0].isInvalidated)
        XCTAssertNoThrow(try recording.encoder.finish())
    }

    func testAnswersOfTheOldEncoderNeitherReachTheFileNorCountForTheNewOne() async throws {
        let recording = Recording(self.directory)
        try await recording.show(at: 0)
        let old = recording.sessions[0]
        old.hold()
        for index in 1..<3 { XCTAssertTrue(try recording.encode(at: index)) }
        await old.waitForAnswers(2)
        old.refuse(-12902)
        XCTAssertThrowsError(try recording.encode(at: 3))
        try await recording.show(at: 4)
        let new = recording.sessions[1]
        new.hold()
        for index in 5..<9 { XCTAssertTrue(try recording.encode(at: index)) }
        old.answer()
        old.answer(-12903)
        XCTAssertEqual(recording.frames.count, 2)
        XCTAssertEqual(recording.failures, [])
        XCTAssertFalse(try recording.encode(at: 9), "The new encoder still works on four")
        await new.waitForAnswers(4)
        for _ in 0..<4 { new.answer() }
        try recording.close(at: 9)
        let shown = try await recording.shown()
        XCTAssertEqual(shown.frames, [0, 4, 5, 6, 7, 8])
    }

    // MARK: - Limits

    func testPicturesOverTheLimitAreLeftOutAndNotKept() throws {
        let recording = Recording(self.directory, isScripted: true)
        for index in 0..<4 { XCTAssertTrue(try recording.encode(at: index)) }
        for index in 4..<8 { XCTAssertFalse(try recording.encode(at: index)) }
        let session = recording.sessions[0]
        XCTAssertEqual(session.asked.count, 4)
        session.answer()
        XCTAssertTrue(try recording.encode(at: 8))
        XCTAssertFalse(try recording.encode(at: 9))
        XCTAssertEqual(session.asked.map(\.time), [0, 1, 2, 3, 8].map(MeetingVideoFileTests.time))
    }

    func testOneKeyFrameAnswersSeveralRequests() throws {
        let recording = Recording(self.directory, isScripted: true)
        XCTAssertTrue(try recording.encode(at: 0))
        let session = recording.sessions[0]
        recording.encoder.requestKeyFrame()
        XCTAssertTrue(try recording.encode(at: 1))
        for _ in 0..<2 { session.answer() }
        recording.encoder.requestKeyFrame()
        for index in 2..<6 { XCTAssertTrue(try recording.encode(at: index)) }
        recording.encoder.requestKeyFrame()
        for _ in 0..<4 { session.answer() }
        XCTAssertTrue(try recording.encode(at: 6))
        XCTAssertEqual(session.asked.map(\.isKey), [true, false, true, false, false, false, false])
    }

    func testRequestedKeyFrameWaitsForAPictureThatIsTaken() throws {
        let recording = Recording(self.directory, isScripted: true)
        for index in 0..<4 { XCTAssertTrue(try recording.encode(at: index)) }
        let session = recording.sessions[0]
        session.answer()
        XCTAssertTrue(try recording.encode(at: 4))
        recording.encoder.requestKeyFrame()
        XCTAssertFalse(try recording.encode(at: 5))
        session.answer()
        XCTAssertTrue(try recording.encode(at: 6))
        XCTAssertEqual(session.asked.map(\.isKey), [true, false, false, false, false, true])
    }

    func testPicturesOutOfOrderAreLeftOut() throws {
        let recording = Recording(self.directory, isScripted: true)
        XCTAssertFalse(try recording.encoder.encode(VideoFrames.buffer((9, 9, 9), width: 320), at: .invalid))
        XCTAssertEqual(recording.sessions.count, 0)
        XCTAssertTrue(try recording.encode(at: 5))
        for index in [5, 3] { XCTAssertFalse(try recording.encode(at: index)) }
        XCTAssertTrue(try recording.encode(at: 6))
    }

    func testRateSettlesUnderItsCeiling() async throws {
        guard (try? MeetingVideoEncoder.HardwareSession()) != nil else { throw XCTSkip("Only the hardware encoder has a hard limit") }
        let recording = Recording(self.directory)
        let pictures = try (0..<5).map { _ in try Self.noise() }
        for index in 0..<100 { try await recording.show(pictures[index % 5], at: index) }
        let sizes = recording.frames.map(\.data.count)
        XCTAssertGreaterThan(sizes.count, 90)
        XCTAssertLessThanOrEqual(sizes.suffix(50).reduce(0, +), 375_000, "10 s of noise, after the encoder has settled")
    }

    // MARK: - Cancelling

    func testNothingComesOutAfterCancelling() async throws {
        let recording = Recording(self.directory)
        try await recording.show(at: 0)
        let session = recording.sessions[0]
        session.hold()
        for index in 1..<3 { XCTAssertTrue(try recording.encode(at: index)) }
        await session.waitForAnswers(2)
        recording.encoder.cancel()
        XCTAssertTrue(session.isInvalidated)
        session.answer()
        session.answer(-12903)
        XCTAssertEqual(recording.frames.count, 1)
        XCTAssertEqual(recording.failures, [])
        XCTAssertFalse(try recording.encode(at: 3))
        XCTAssertNoThrow(try recording.encoder.finish())
        XCTAssertEqual(recording.sessions.count, 1)
    }

    func testCancellingWaitsForARunningAnswer() async throws {
        let recording = Recording(self.directory, isScripted: true)
        XCTAssertTrue(try recording.encode(at: 0))
        let session = recording.sessions[0], log = Log(), gate = DispatchSemaphore(value: 0)
        let isTold = self.expectation(description: "told"), isCancelled = self.expectation(description: "cancelled")
        recording.onOutput { isTold.fulfill(); gate.wait(); log.add("answer") }
        DispatchQueue.global().async { session.answer(-12903) }
        await self.fulfillment(of: [isTold], timeout: 10)
        let encoder = recording.encoder
        DispatchQueue.global().async { encoder.cancel(); log.add("cancelled"); isCancelled.fulfill() }
        await self.fulfillment(of: [session.invalidated], timeout: 10)
        gate.signal()
        await self.fulfillment(of: [isCancelled], timeout: 10)
        XCTAssertEqual(log.entries, ["answer", "cancelled"])
    }

    func testCancellingWhileTheEncoderStartsLeavesNone() throws {
        let recording = Recording(self.directory, isScripted: true)
        recording.onStart { recording.encoder.cancel() }
        XCTAssertFalse(try recording.encode(at: 0))
        XCTAssertEqual(recording.sessions.map(\.isInvalidated), [true])
        XCTAssertEqual(recording.sessions[0].asked.count, 0)
    }

    func testEncoderReleasedInsideItsAnswerDoesNotWaitForItself() async throws {
        let script = Script(), holder = Holder()
        holder.encoder = MeetingVideoEncoder { script } output: { _ in holder.encoder = nil }
        try holder.encoder?.encode(VideoFrames.buffer((9, 9, 9), width: 320), at: MeetingVideoFileTests.time(0))
        script.answer(-12903)
        await self.fulfillment(of: [script.invalidated], timeout: 10)
        XCTAssertNil(holder.encoder)
        XCTAssertFalse(script.isInvalidatedInsideAnAnswer)
    }

    // MARK: - Support

    private static func assertColor(_ picture: VideoFrames.Picture, _ color: VideoFrames.Color, line: UInt = #line) {
        XCTAssertEqual(Double(picture.red), Double(color.red), accuracy: 6, "\(color)", line: line)
        XCTAssertEqual(Double(picture.green), Double(color.green), accuracy: 6, "\(color)", line: line)
        XCTAssertEqual(Double(picture.blue), Double(color.blue), accuracy: 6, "\(color)", line: line)
    }

    private static func noise() throws -> CVPixelBuffer {
        let buffer = try VideoFrames.buffer((128, 128, 128), width: 1920, height: 1080)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        arc4random_buf(try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(buffer, 0)), CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) * 1080)
        return buffer
    }
}

private nonisolated final class Holder: @unchecked Sendable { var encoder: MeetingVideoEncoder? }

private nonisolated final class Log: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    var entries: [String] { self.lock.withLock { self.stored } }
    func add(_ entry: String) { self.lock.withLock { self.stored.append(entry) } }
}

/// An encoder with a real file behind it. Scripted ones answer only when told to and make no frames.
private nonisolated final class Recording: @unchecked Sendable {
    let file: MeetingVideoFile
    let url: URL
    private(set) var encoder: MeetingVideoEncoder
    private let lock = NSLock()
    private var results: [Result<MeetingVideoFile.Frame, MeetingVideoEncoder.Failure>] = []
    private var made: [Script] = []
    private var refusals = 0
    private var started: (() -> Void)?
    private var told: (() -> Void)?
    private var answered: (() -> Void)?

    init(_ directory: URL, isScripted: Bool = false) {
        self.file = MeetingVideoFile(sessionDirectory: directory)
        self.url = MeetingVideoFile.url(in: directory)
        self.encoder = MeetingVideoEncoder { _ in }
        self.encoder = MeetingVideoEncoder { [unowned self] in
            try self.lock.withLock {
                guard self.refusals == 0 else { self.refusals -= 1; throw MeetingVideoEncoder.Failure.cannotStart(-12908) }
            }
            let script = Script(isScripted ? nil : try MeetingVideoEncoder.HardwareSession(requiresHardware: false)) { [unowned self] in self.answered?() }
            self.lock.withLock { self.made.append(script) }
            self.started?()
            return script
        } output: { [unowned self] result in
            if case let .success(frame) = result {
                do { if try self.file.append(frame).needsKeyFrame { self.encoder.requestKeyFrame() } } catch { XCTFail("\(error)") }
            }
            self.lock.withLock { self.results.append(result) }
            self.told?()
        }
    }

    var sessions: [Script] { self.lock.withLock { self.made } }
    var frames: [MeetingVideoFile.Frame] { self.lock.withLock { self.results.compactMap { try? $0.get() } } }
    var failures: [MeetingVideoEncoder.Failure] {
        self.lock.withLock { self.results.compactMap { if case let .failure(failure) = $0 { failure } else { nil } } }
    }

    func refuseSessions(_ count: Int) { self.lock.withLock { self.refusals = count } }
    func onStart(_ action: @escaping () -> Void) { self.started = action }
    func onOutput(_ action: @escaping () -> Void) { self.told = action }

    func encode(at index: Int) throws -> Bool {
        let gray = UInt8(20 + 10 * index)
        return try self.encoder.encode(VideoFrames.buffer((gray, gray, gray), width: 1920, height: 1080), at: MeetingVideoFileTests.time(index))
    }

    func show(at index: Int) async throws {
        let gray = UInt8(20 + 10 * index)
        try await self.show((gray, gray, gray), at: index)
    }

    func show(_ color: VideoFrames.Color, at index: Int, width: Int = 1920, isBT601: Bool = false) async throws {
        try await self.show(VideoFrames.buffer(color, width: width, height: 1080, isBT601: isBT601), at: index)
    }

    /// Like a call, where the answer comes long before the next picture.
    func show(_ picture: CVPixelBuffer, at index: Int) async throws {
        let isAnswered = XCTestExpectation(description: "picture \(index)")
        self.answered = { isAnswered.fulfill() }
        XCTAssertTrue(try self.encoder.encode(picture, at: MeetingVideoFileTests.time(index)))
        let result = await XCTWaiter().fulfillment(of: [isAnswered], timeout: 20)
        XCTAssertEqual(result, .completed)
        self.answered = nil
    }

    func close(at index: Int) throws {
        try self.encoder.finish()
        try self.file.close(at: MeetingVideoFileTests.time(index))
    }

    func shown() async throws -> (frames: [Int], keys: [Int]) {
        (try await VideoFrames.pictures(self.url).map { Int(((Double($0.green) - 20) / 10).rounded()) }, try await VideoFrames.keys(self.url))
    }
}

/// Stands between `MeetingVideoEncoder` and the system's encoder, or instead of it.
private nonisolated final class Script: MeetingVideoEncoder.Session, @unchecked Sendable {
    typealias Reply = @Sendable (OSStatus, CMSampleBuffer?) -> Void
    let invalidated = XCTestExpectation(description: "invalidated")
    private let system: MeetingVideoEncoder.HardwareSession?
    private let didAnswer: () -> Void
    private let lock = NSLock()
    private var held: [(sample: CMSampleBuffer?, reply: Reply)] = []
    private var isHolding: Bool
    private var refusal = noErr
    private var pictures: [(time: CMTime, isKey: Bool)] = []
    private var invalidations = 0
    private var expected: (count: Int, expectation: XCTestExpectation)?
    private var answering: pthread_t?
    private var insideAnswer = false

    init(_ system: MeetingVideoEncoder.HardwareSession? = nil, didAnswer: @escaping () -> Void = {}) {
        self.didAnswer = didAnswer
        self.system = system
        self.isHolding = system == nil
        self.invalidated.assertForOverFulfill = false
    }

    var asked: [(time: CMTime, isKey: Bool)] { self.lock.withLock { self.pictures } }
    var isInvalidated: Bool { self.lock.withLock { self.invalidations > 0 } }
    var isInvalidatedInsideAnAnswer: Bool { self.lock.withLock { self.insideAnswer } }

    func refuse(_ status: OSStatus) { self.lock.withLock { self.refusal = status } }
    func hold() { self.lock.withLock { self.isHolding = true } }
    func breakEncoder() { self.system?.invalidate() }

    func waitForAnswers(_ count: Int) async {
        let expectation = XCTestExpectation(description: "\(count) answers")
        self.lock.withLock {
            self.expected = (count, expectation)
            if self.held.count >= count { expectation.fulfill() }
        }
        let result = await XCTWaiter().fulfillment(of: [expectation], timeout: 20)
        XCTAssertEqual(result, .completed)
    }

    /// The oldest held answer, or an error in its place.
    func answer(_ status: OSStatus = noErr) {
        let answer = self.lock.withLock {
            self.answering = pthread_self()
            return self.held.removeFirst()
        }
        answer.reply(status, status == noErr ? answer.sample : nil)
        self.lock.withLock { self.answering = nil }
    }

    func encode(_ picture: CVPixelBuffer, at time: CMTime, isKey: Bool, reply: @escaping Reply) -> OSStatus {
        let refusal = self.lock.withLock {
            self.pictures.append((time, isKey))
            if self.system == nil, self.refusal == noErr { self.held.append((nil, reply)) }
            return self.refusal
        }
        guard refusal == noErr, let system = self.system else { return refusal }
        return system.encode(picture, at: time, isKey: isKey) { status, sample in
            let isHeld = self.lock.withLock {
                guard self.isHolding else { return false }
                self.held.append((sample, reply))
                if let expected = self.expected, self.held.count == expected.count { expected.expectation.fulfill() }
                return true
            }
            guard !isHeld else { return }
            reply(status, sample)
            self.didAnswer()
        }
    }

    func complete() -> OSStatus {
        let refusal = self.lock.withLock { self.refusal }
        return refusal == noErr ? self.system?.complete() ?? noErr : refusal
    }

    func invalidate() {
        self.lock.withLock {
            self.invalidations += 1
            if let answering = self.answering, pthread_equal(answering, pthread_self()) != 0 { self.insideAnswer = true }
        }
        self.invalidated.fulfill()
        self.system?.invalidate()
    }
}
