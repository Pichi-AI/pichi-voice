@testable import FluidVoice_Debug
import XCTest

final class MeetingClockTests: XCTestCase {
    func testCompactControlsAndTranscriptTimestampsAgreeAcrossHourBoundaries() {
        let cases: [(TimeInterval, String, String)] = [
            (0, "0:00", "00:00"),
            (7.9, "0:07", "00:07"),
            (59.999, "0:59", "00:59"),
            (60, "1:00", "01:00"),
            (599.99, "9:59", "09:59"),
            (600, "10:00", "10:00"),
            (3599.999, "59:59", "59:59"),
            (3600, "1:00:00", "1:00:00"),
            (7384.7, "2:03:04", "2:03:04"),
            (86461, "24:01:01", "24:01:01"),
        ]
        for (seconds, compact, timestamp) in cases {
            XCTAssertEqual(MeetingTranscriptExporter.durationText(seconds), compact)
            XCTAssertEqual(MeetingTranscriptExporter.timestampText(seconds), timestamp)
        }
    }

    func testAnUnknownOrOutOfRangeDurationCannotBreakTheClock() {
        for value in [-1.0, -.infinity, .infinity, .nan, .greatestFiniteMagnitude, Double(Int.max)] {
            XCTAssertEqual(MeetingTranscriptExporter.durationText(value), "0:00")
            XCTAssertEqual(MeetingTranscriptExporter.timestampText(value), "00:00")
        }
        let hours = Double(Int32.max) + 1
        XCTAssertEqual(MeetingTranscriptExporter.durationText(hours * 3600), "2147483648:00:00")
    }
}
