import CoreMedia
@testable import FluidVoice_Debug
import XCTest

final class MeetingVideoAdmissionTests: XCTestCase {
    // MARK: - Pause and lost source

    func testPictureChangedDuringThePauseIsNotReleased() {
        var call = Call()
        call.start(at: 0)
        call.show("call", at: 1000)
        call.show("shortly before", at: 1700)
        call.stop(at: 2000)
        call.show("private", at: 2300)
        call.show("private, late", at: 2900, arriving: 3100)
        call.start(at: 3000)
        call.show("private, very late", at: 2999, arriving: 3200)
        call.show("after", at: 3600)
        call.advance(to: 10_000)
        XCTAssertEqual(call.released, [.init("call", 1000), .init("after", 3600)])
    }

    func testPictureCapturedBeforeThePauseAndArrivingAfterItIsDropped() {
        var call = Call()
        call.start(at: 0)
        call.stop(at: 2000)
        call.show("before", at: 1900, arriving: 2100)
        XCTAssertNil(call.admission.nextRelease)
        call.start(at: 2200)
        call.show("before, later still", at: 1950, arriving: 2300)
        call.advance(to: 10_000)
        XCTAssertEqual(call.released, [])
    }

    func testLostCallDropsWhatWaitsAndRepeatsNothing() {
        var call = Call()
        call.start(at: 0)
        call.show("shown", at: 1000)
        for time in [1600, 1800, 2000] { call.show("waiting", at: time) }
        XCTAssertEqual(call.admission.waitingCount, 3)
        call.stop(at: 2050)
        XCTAssertEqual(call.admission.waitingCount, 0)
        call.advance(to: 5000)
        call.start(at: 5000)
        call.advance(to: 10_000)
        XCTAssertEqual(call.released, [.init("shown", 1000)])
    }

    func testPauseShorterThanTheMarginStillCounts() {
        var call = Call()
        call.start(at: 0)
        call.show("before", at: 900)
        call.stop(at: 1000)
        call.start(at: 1050)
        call.show("after", at: 1100)
        call.show("much later", at: 2000)
        call.advance(to: 10_000)
        XCTAssertEqual(call.released, [.init("after", 1550), .init("much later", 2000)])
    }

    func testStartCannotReachBackBeforeTheLoss() {
        var call = Call()
        call.start(at: 0)
        call.stop(at: 2000)
        call.start(at: 1000)
        call.show("before the loss", at: 1900, arriving: 2100)
        XCTAssertEqual(call.admission.waitingCount, 0)
        call.show("after it", at: 2100)
        call.advance(to: 10_000)
        XCTAssertEqual(call.released, [.init("after it", 2500)])
    }

    func testSecondStartIsANewSource() {
        var call = Call()
        call.start(at: 0)
        call.show("one window", at: 1000)
        call.start(at: 1200)
        call.show("another", at: 1800)
        call.advance(to: 10_000)
        XCTAssertEqual(call.released, [.init("another", 1800)])
    }

    // MARK: - Still picture

    func testStillPictureAppearsAfterTheStartAndAfterThePause() {
        var call = Call()
        call.start(at: 1000)
        call.show("first", at: 1010)
        call.advance(to: 1509)
        XCTAssertEqual(call.released, [])
        call.advance(to: 1510)
        XCTAssertEqual(call.released, [.init("first", 1500)])
        call.stop(at: 5000)
        call.start(at: 8000)
        call.show("again", at: 8200)
        call.advance(to: 8700)
        XCTAssertEqual(call.released, [.init("first", 1500), .init("again", 8500)])
    }

    func testNewerPictureReplacesTheOneFromTheStart() {
        var call = Call()
        call.start(at: 0)
        call.show("first", at: 10)
        call.show("second", at: 210)
        XCTAssertEqual(call.admission.waitingCount, 1)
        call.show("third", at: 510)
        XCTAssertEqual(call.admission.waitingCount, 1)
        call.show("fourth", at: 710)
        call.advance(to: 10_000)
        XCTAssertEqual(call.released, [.init("third", 510), .init("fourth", 710)])
    }

    // MARK: - Margin

    func testMarginIsExactOnBothSides() {
        for (loss, expected) in [(1499, []), (1500, [Shown("edge", 1000)])] {
            var call = Call()
            call.start(at: 500)
            call.show("edge", at: 1000)
            call.show("one after", at: 1001)
            XCTAssertEqual(call.admission.waitingCount, 2, "Exactly half a second after the start is not early")
            call.advance(to: loss)
            call.stop(at: loss)
            call.advance(to: 10_000)
            XCTAssertEqual(call.released, expected)
        }
        var call = Call()
        call.start(at: 500)
        call.show("too early", at: 499, arriving: 600)
        XCTAssertEqual(call.admission.waitingCount, 0)
        call.show("at once", at: 500, arriving: 600)
        call.advance(to: 10_000)
        XCTAssertEqual(call.released, [.init("at once", 1000)])
    }

    // MARK: - Limits and times

    func testOldestAndNewestStayWhenTooManyWait() {
        var call = Call()
        call.start(at: 0)
        for time in stride(from: 1000, through: 1450, by: 50) {
            call.show("\(time)", at: time)
            XCTAssertLessThanOrEqual(call.admission.waitingCount, 4)
        }
        call.advance(to: 10_000)
        XCTAssertEqual(call.released, [.init("1000", 1000), .init("1050", 1050), .init("1100", 1100), .init("1450", 1450)])
    }

    func testLateCallReleasesEverythingInOrder() {
        var call = Call()
        call.start(at: 0)
        for time in [1000, 1200, 1400] { call.show("\(time)", at: time) }
        XCTAssertEqual(call.admission.release(at: Call.time(5000)).map(\.picture), ["1000", "1200", "1400"])
        XCTAssertNil(call.admission.nextRelease)
    }

    func testPicturesWithWrongTimesAreLeftOut() {
        var call = Call()
        call.start(at: 0)
        call.show("good", at: 1000)
        call.show("same time", at: 1000, arriving: 1010)
        call.show("older", at: 900, arriving: 1020)
        call.show("far ahead", at: 60_000, arriving: 1030)
        for time in [CMTime.invalid, .indefinite, .positiveInfinity, .negativeInfinity] {
            call.admission.add("no time", capturedAt: time, now: Call.time(1040))
            call.admission.add("no clock", capturedAt: Call.time(1040), now: time)
        }
        XCTAssertEqual(call.admission.waitingCount, 1)
        for time in [CMTime.invalid, .positiveInfinity] { XCTAssertTrue(call.admission.release(at: time).isEmpty) }
        call.show("next", at: 1200)
        call.advance(to: 100_000)
        XCTAssertEqual(call.released, [.init("good", 1000), .init("next", 1200)])
    }

    func testEventsWithoutATimeAllowNothing() {
        var call = Call()
        for time in [CMTime.invalid, .indefinite, .positiveInfinity, .negativeInfinity] {
            call.admission.start(at: time)
            call.show("no start", at: 1000)
        }
        XCTAssertEqual(call.admission.waitingCount, 0)
        call.start(at: 2000)
        call.show("dropped", at: 2600)
        XCTAssertEqual(call.admission.waitingCount, 1)
        call.admission.stop(at: .invalid)
        call.show("no source", at: 2700)
        call.advance(to: 10_000)
        XCTAssertEqual(call.released, [])
    }

    func testReleasedTimesGrowWhenAPictureComesLate() {
        var call = Call()
        call.start(at: 0)
        call.show("first", at: 100)
        call.advance(to: 650)
        call.show("late", at: 300, arriving: 650)
        call.advance(to: 10_000)
        XCTAssertEqual(call.released, [.init("first", 500), .init("late", 501)])
    }

    // MARK: - Next call

    func testNextCallIsNeededOnlyWhileAPictureWaits() {
        var call = Call()
        XCTAssertNil(call.admission.nextRelease)
        call.start(at: 0)
        XCTAssertNil(call.admission.nextRelease)
        call.show("one", at: 1000)
        call.show("two", at: 1200)
        XCTAssertEqual(call.admission.nextRelease, Call.time(1500))
        call.advance(to: 1500)
        XCTAssertEqual(call.admission.nextRelease, Call.time(1700))
        call.advance(to: 60_000)
        XCTAssertNil(call.admission.nextRelease)
        XCTAssertEqual(call.calls, 2)
        call.show("three", at: 61_000)
        call.stop(at: 61_100)
        XCTAssertNil(call.admission.nextRelease)
    }

    // MARK: - Times for the file

    func testSettledTimeIsNeverLaterThanTheNextPicture() {
        var call = Call()
        call.start(at: 0)
        call.show("still", at: 700)
        XCTAssertEqual(call.settle(at: 1190), 690)
        XCTAssertEqual(call.settle(at: 5000), 700, "It is due but not released yet")
        call.advance(to: 5000)
        XCTAssertEqual(call.settle(at: 1200), 701)
        XCTAssertEqual(call.settle(at: 5000), 4500, "The still picture stands")
        XCTAssertEqual(call.settle(at: 4000), 4500)
        call.show("late", at: 4300, arriving: 5010)
        call.show("late too", at: 4400, arriving: 5020)
        call.advance(to: 5100)
        XCTAssertEqual(call.released, [.init("still", 700), .init("late", 4500), .init("late too", 4501)])
    }

    func testSettledTimeWaitsForTheStillPictureOfTheStart() {
        var call = Call()
        call.start(at: 0)
        call.show("still", at: 10)
        XCTAssertEqual(call.settle(at: 5000), 500)
        call.advance(to: 5000)
        XCTAssertEqual(call.released, [.init("still", 500)])
    }

    func testStopGivesATimeAfterTheLastPicture() {
        var call = Call()
        call.start(at: 0)
        call.show("shown", at: 1000)
        call.advance(to: 1600)
        XCTAssertEqual(call.stop(at: 1800), 1800)
        XCTAssertEqual(call.settle(at: 9000), 1800)
        call.start(at: 2000)
        call.show("again", at: 3000)
        call.advance(to: 3600)
        XCTAssertEqual(call.stop(at: 2900), 3001, "Told too late: the picture is released already")
    }

    // MARK: - Into the file

    func testFileHasNoPictureOfThePause() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("meeting-video-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("tracks"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = MeetingVideoFile(sessionDirectory: directory)
        let encoder = MeetingVideoEncoder { try MeetingVideoEncoder.HardwareSession(requiresHardware: false) } output: { result in
            do { try file.append(result.get()) } catch { XCTFail("\(error)") }
        }
        let green: VideoFrames.Color = (40, 200, 40), blue: VideoFrames.Color = (50, 60, 220)
        let red: VideoFrames.Color = (220, 40, 40), yellow: VideoFrames.Color = (230, 200, 40)
        var admission = MeetingVideoAdmission<CVPixelBuffer>()
        func add(_ color: VideoFrames.Color, at time: Int, arriving: Int? = nil) throws {
            let picture = try VideoFrames.buffer(color, width: 1920, height: 1080)
            admission.add(picture, capturedAt: Call.time(time), now: Call.time(arriving ?? time))
        }
        func record(until time: Int) throws {
            while let next = admission.nextRelease, next <= Call.time(time) {
                let released = admission.release(at: next)
                guard !released.isEmpty else { return XCTFail("Called for nothing") }
                for admitted in released { XCTAssertTrue(try encoder.encode(admitted.picture, at: admitted.time)) }
            }
        }

        admission.start(at: Call.time(100_000))
        try add(green, at: 100_010)
        try record(until: 101_000)
        try add(blue, at: 101_000)
        try record(until: 101_900)
        try add(red, at: 101_900)
        let paused = admission.stop(at: Call.time(102_000))
        try encoder.finish()
        try file.interrupt(.paused, at: paused)
        try add(red, at: 102_300)
        try record(until: 103_000)
        admission.start(at: Call.time(103_000))
        try add(red, at: 102_900, arriving: 103_010)
        try add(yellow, at: 103_050)
        try record(until: 104_500)
        try encoder.finish()
        try file.flush(at: admission.settle(at: Call.time(104_500)))
        try file.close(at: admission.stop(at: Call.time(104_600)))

        let pictures = try await VideoFrames.pictures(MeetingVideoFile.url(in: directory))
        XCTAssertEqual(pictures.map { Int(($0.time.seconds * 1000).rounded()) }, [0, 500, 3000])
        for (picture, color) in zip(pictures, [green, blue, yellow]) {
            for (value, expected) in [(picture.red, color.red), (picture.green, color.green), (picture.blue, color.blue)] {
                XCTAssertEqual(Double(value), Double(expected), accuracy: 12)
            }
        }
        let timeline = try JSONDecoder().decode(
            MeetingVideoFile.Timeline.self,
            from: Data(contentsOf: MeetingVideoFile.timelineURL(in: directory))
        )
        XCTAssertEqual(timeline.events.filter { $0.kind == .gap }, [.init(kind: .gap, at: 102 * 90_000, reason: .paused)])
    }
}

private nonisolated struct Shown: Equatable {
    var picture: String
    var time: Int

    init(_ picture: String, _ time: Int) {
        self.picture = picture
        self.time = time
    }
}

/// Makes the calls the way the recorder does: `release` only when asked for, exactly then. Times are milliseconds.
private nonisolated struct Call {
    var admission = MeetingVideoAdmission<String>()
    private(set) var released: [Shown] = []
    private(set) var calls = 0

    static func time(_ milliseconds: Int) -> CMTime { CMTime(value: CMTimeValue(milliseconds), timescale: 1000) }
    private static func milliseconds(_ time: CMTime) -> Int { Int((time.seconds * 1000).rounded()) }

    mutating func start(at time: Int) {
        self.advance(to: time)
        self.admission.start(at: Self.time(time))
    }

    @discardableResult
    mutating func stop(at time: Int) -> Int { Self.milliseconds(self.admission.stop(at: Self.time(time))) }

    mutating func settle(at time: Int) -> Int { Self.milliseconds(self.admission.settle(at: Self.time(time))) }

    mutating func show(_ picture: String, at time: Int, arriving: Int? = nil) {
        self.advance(to: arriving ?? time)
        self.admission.add(picture, capturedAt: Self.time(time), now: Self.time(arriving ?? time))
    }

    mutating func advance(to time: Int) {
        while let next = self.admission.nextRelease, next <= Self.time(time) {
            let admitted = self.admission.release(at: next)
            self.calls += 1
            self.released += admitted.map { Shown($0.picture, Self.milliseconds($0.time)) }
            guard !admitted.isEmpty else { return XCTFail("Called for nothing") }
        }
    }
}
