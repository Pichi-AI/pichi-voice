@testable import FluidVoice_Debug
import Foundation
import SQLite3
import XCTest

final class AnalyticsErrorCodeTests: XCTestCase {
    private enum UnreviewedError: Error {
        case rejected(String)
    }

    func testAppSwiftErrorsSendTypeAndCaseWithoutPayload() {
        XCTAssertEqual(
            AnalyticsErrorCode(MeetingCaptureError.applicationUnavailable("Alice's private call")),
            AnalyticsErrorCode(domain: "MeetingCaptureError", code: "applicationUnavailable")
        )
        XCTAssertEqual(
            AnalyticsErrorCode(MeetingCaptureError.microphoneUnavailable),
            AnalyticsErrorCode(domain: "MeetingCaptureError", code: "microphoneUnavailable")
        )
    }

    func testApprovedDomainsKeepTheirNameAndNumber() {
        XCTAssertEqual(
            AnalyticsErrorCode(NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)),
            AnalyticsErrorCode(domain: NSURLErrorDomain, code: "-1009")
        )
        XCTAssertEqual(
            AnalyticsErrorCode(NSError(domain: "LLMClient", code: 3)),
            AnalyticsErrorCode(domain: "LLMClient", code: "3")
        )
    }

    func testUnreviewedDomainsAreReplacedButKeepTheCode() {
        XCTAssertEqual(
            AnalyticsErrorCode(NSError(domain: "com.example.Alice Smith's project", code: 7)),
            AnalyticsErrorCode(domain: "other", code: "7")
        )
        XCTAssertEqual(
            AnalyticsErrorCode(UnreviewedError.rejected("Alice's weekly sync")),
            AnalyticsErrorCode(domain: "other", code: "rejected")
        )
    }

    func testMeetingOperationsMapToTheirAreas() {
        let operations: [MeetingFailureOperation] = [
            .start, .startConfiguration, .stop, .retry, .processing, .save, .unexpectedStop, .microphoneToggle,
        ]
        XCTAssertEqual(operations.map { AnalyticsErrorArea($0).rawValue }, operations.map { "meeting_\($0.rawValue)" })
    }

    func testCancellationIsNotAnError() {
        XCTAssertNil(AnalyticsErrorCode(CancellationError()))
    }

    func testErrorReportIsReadyAtOnceAndQueuedOncePerDayForEachFailure() throws {
        let outbox = try AnalyticsTestOutbox()
        let database = outbox.database
        let monday = Date(timeIntervalSince1970: 1_736_121_600) // 2025-01-06 UTC
        let tuesday = monday.addingTimeInterval(24 * 60 * 60)
        let microphone = AnalyticsErrorCode(domain: "MeetingCaptureError", code: "microphoneUnavailable")
        let offline = AnalyticsErrorCode(domain: NSURLErrorDomain, code: "-1009")

        try database.recordError(area: .meetingStart, code: microphone, at: monday)
        try database.recordError(area: .meetingStart, code: microphone, at: monday.addingTimeInterval(60))
        try database.recordError(area: .meetingStop, code: microphone, at: monday.addingTimeInterval(120))
        try database.recordError(area: .meetingStart, code: offline, at: monday.addingTimeInterval(180))
        try database.recordError(area: .meetingStart, code: microphone, at: tuesday)

        let events = try outbox.events(at: tuesday.addingTimeInterval(1))
        XCTAssertEqual(events.map(\.name), Array(repeating: AnalyticsEvent.errorOccurred.rawValue, count: 4))
        XCTAssertEqual(events.map { $0.properties["area"] as? String },
                       ["meeting_start", "meeting_stop", "meeting_start", "meeting_start"])
        XCTAssertEqual(events.map { $0.properties["error_domain"] as? String },
                       ["MeetingCaptureError", "MeetingCaptureError", NSURLErrorDomain, "MeetingCaptureError"])
        XCTAssertEqual(events.map { $0.properties["error_code"] as? String },
                       ["microphoneUnavailable", "microphoneUnavailable", "-1009", "microphoneUnavailable"])
    }

    func testErrorReportPassesTheUploadAllowlist() throws {
        let outbox = try AnalyticsTestOutbox()
        let database = outbox.database
        let code = AnalyticsErrorCode(domain: "LLMClient", code: "3")
        try database.recordError(area: .summary, code: code, at: Date(timeIntervalSince1970: 1_736_121_600))

        let batch = try outbox.uploadedBatch()
        XCTAssertEqual(batch.count, 1)
        XCTAssertEqual(batch.first?["event"] as? String, AnalyticsEvent.errorOccurred.rawValue)
        let properties = try XCTUnwrap(batch.first?["properties"] as? [String: Any])
        XCTAssertEqual(properties["area"] as? String, "summary")
        XCTAssertEqual(properties["error_domain"] as? String, "LLMClient")
        XCTAssertEqual(properties["error_code"] as? String, "3")
    }

    func testDetailedOptOutKeepsQueuedErrorsAndTheirDailyLimit() async throws {
        let reports = try AnalyticsTestReports()
        let microphone = AnalyticsErrorCode(domain: "MeetingCaptureError", code: "microphoneUnavailable")
        let daily = try reports.context(.daily)

        let accepted = try await reports.core(.daily).recordError(area: .meetingStart, code: microphone, context: daily)
        try await reports.core(.detailed).recordOnboardingStarted(origin: .firstRun, context: reports.context(.detailed))
        XCTAssertTrue(accepted)
        XCTAssertEqual(try reports.queued(.detailed), [AnalyticsEvent.onboardingStarted.rawValue])

        try await reports.setEnabled(false, for: .detailed)
        _ = try await reports.core(.daily).recordError(area: .meetingStart, code: microphone, context: daily)

        XCTAssertEqual(try reports.queued(.detailed), [])
        XCTAssertEqual(try reports.queued(.daily), [AnalyticsEvent.errorOccurred.rawValue])
    }

    func testDailyOptOutRemovesQueuedErrorsAndStopsNewOnes() async throws {
        let reports = try AnalyticsTestReports()
        let daily = try reports.context(.daily)
        let first = AnalyticsErrorCode(domain: "MeetingCaptureError", code: "microphoneUnavailable")
        let second = AnalyticsErrorCode(domain: "LLMClient", code: "3")
        _ = try await reports.core(.daily).recordError(area: .meetingStart, code: first, context: daily)
        try await reports.core(.detailed).recordOnboardingStarted(origin: .firstRun, context: reports.context(.detailed))

        try await reports.setEnabled(false, for: .daily)
        let accepted = try await reports.core(.daily).recordError(area: .summary, code: second, context: daily)

        XCTAssertFalse(accepted)
        XCTAssertEqual(try reports.queued(.daily), [])
        XCTAssertEqual(try reports.queued(.detailed), [AnalyticsEvent.onboardingStarted.rawValue],
                       "The detailed report keeps its own choice")
    }

    /// Up to 0.7 one queue held every report. What still waited there after the update went out with the detailed report,
    /// also when the person had switched the daily one off, which is the one that carries errors and crashes.
    func testErrorsAndCrashesAnEarlierVersionQueuedLeaveTheDetailedReport() async throws {
        let reports = try AnalyticsTestReports()
        let queue = reports.url(.detailed)
        do {
            let earlier = try AnalyticsDatabase(url: queue, distinctID: "earlier-version", appVersion: "0.7.1")
            try earlier.recordError(area: .meetingStart, code: AnalyticsErrorCode(domain: "LLMClient", code: "3"), at: Date())
            try earlier.recordCrash(AnalyticsCrashReport(identity: "fixture", exceptionType: "1", signal: "11", objcException: "",
                                                         appVersion: "0.7.1", appBuild: "1"), at: Date())
            try earlier.recordOnboardingStarted(origin: .firstRun, at: Date())
            XCTAssertEqual(try earlier.readyOutbox(limit: 10, at: .distantFuture).count, 3)
        }
        // The queue of an earlier version has no layout number.
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(queue.path, &connection), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(connection, "PRAGMA user_version = 0", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_close(connection), SQLITE_OK)

        try await reports.setEnabled(true, for: .detailed)
        try await reports.setEnabled(false, for: .daily)

        XCTAssertEqual(try reports.queued(.detailed), [AnalyticsEvent.onboardingStarted.rawValue])
        XCTAssertEqual(try reports.queued(.daily), [])
    }
}
