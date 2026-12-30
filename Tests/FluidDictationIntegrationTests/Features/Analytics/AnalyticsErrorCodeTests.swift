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

    func testSyntheticDomainAndMessageCannotBecomeTechnicalCodes() throws {
        let module = try XCTUnwrap(String(reflecting: AnalyticsErrorCode.self).split(separator: ".").first)
        let error = NSError(domain: "\(module).NameMarker", code: 19, userInfo: [
            NSLocalizedDescriptionKey: "SpeechMarker /private/PathMarker https://example.invalid/LinkMarker",
        ])
        XCTAssertEqual(AnalyticsErrorCode(error), AnalyticsErrorCode(domain: "other", code: "19"))
        XCTAssertEqual(MeetingSessionFailure.diagnosticCode(for: error), "other.19")
        XCTAssertEqual(AnalyticsFailureLog.upload(.profile, .failure(error)),
                       "Analytics upload outcome=failed queue=profile errorCode=other.19")
    }

    func testReviewedFieldsAreRebuiltFromSQLiteOnEveryRetry() throws {
        let outbox = try AnalyticsTestOutbox()
        let database = outbox.database
        let date = Date(timeIntervalSince1970: 1_736_121_600)
        try database.recordError(area: .meetingStart, code: .init(domain: "NameMarker", code: "RawErrorMarker"), at: date)
        try database.recordError(area: .meetingStop, code: .init(domain: "MeetingCaptureError", code: "writerFailed"), at: date)
        let crash = AnalyticsCrashReport(
            identity: "IdentityMarker",
            exceptionType: "TitleMarker",
            signal: "SignalMarker",
            objcException: "SpeechMarker",
            appVersion: "VersionMarker",
            appBuild: "/private/PathMarker"
        )
        try database.recordCrash(crash, at: date)
        let processing = AnalyticsMeetingProcessing(
            meetingApp: "https://example.invalid/LinkMarker",
            captureMode: .inRoom,
            duration: nil,
            outcome: .failed,
            stage: .transcribing,
            trigger: .retry
        )
        try database.recordMeetingProcessingFinished(processing, at: date)
        let initial = try database.readyOutbox(limit: 10, at: date)
        XCTAssertEqual(initial.count, 4)
        for status in [503, 200] {
            let batch = try outbox.uploadedBatch()
            XCTAssertEqual(batch.count, 4)
            XCTAssertEqual(batch.compactMap { $0["uuid"] as? String }, initial.map(\.id))
            let body = try JSONSerialization.data(withJSONObject: batch)
            XCTAssertNil(body.range(of: Data("Marker".utf8)))
            let fields = try batch.map { try XCTUnwrap($0["properties"] as? [String: Any]) }
            XCTAssertEqual(fields[0]["error_domain"] as? String, "other")
            XCTAssertEqual(fields[0]["error_code"] as? String, "other")
            XCTAssertEqual(fields[1]["error_code"] as? String, "writerFailed")
            XCTAssertEqual(fields[2]["signal"] as? String, "other")
            XCTAssertEqual(fields[3]["meeting_app"] as? String, "other")
            XCTAssertEqual(fields[3]["trigger"] as? String, "retry")
            try database.completeUpload(ids: initial.map(\.id), status: status, at: date)
            XCTAssertTrue(try database.readyOutbox(limit: 10, at: date).isEmpty)
        }
        XCTAssertFalse(try database.hasPendingOutboxItems())
    }

    func testLegacyTechnicalRowCannotSmuggleTextThroughAnotherEventsFields() throws {
        let config = AnalyticsConfig(postHogApiKey: "phc_fixture", postHogHost: "https://synthetic.invalid")
        let id = UUID().uuidString
        func item(_ profile: String, timestamp: String) throws -> AnalyticsOutboxItem {
            let row: [String: Any] = [
                "event": "meeting_recording_finished", "timestamp": timestamp, "uuid": id,
                "properties": [
                    "distinct_id": profile, "meeting_app": "zoom", "mute_sync": true, "capture_mode": "online_call",
                    "stop_kind": "NameMarker", "call_mute_seen": "SpeechMarker", "duration_bucket": "TitleMarker",
                    "feedback_text": "SpeechMarker", "error_code": "RawErrorMarker", "app_version": "NameMarker",
                    "chip": "PathMarker", "session": "SessionMarker", "mode": ["url": "https://example.invalid/LinkMarker"],
                ] as [String: Any],
            ]
            return AnalyticsOutboxItem(id: id, payload: try JSONSerialization.data(withJSONObject: row))
        }
        let profile = UUID().uuidString
        let time = "2026-01-01T00:00:00Z"
        let request = try AnalyticsUploadTransport.request(items: [
            item(profile, timestamp: time), item("ProfileMarker", timestamp: time), item(profile, timestamp: "TimeMarker"),
        ], config: config)
        let body = try XCTUnwrap(request.httpBody)
        XCTAssertNil(body.range(of: Data("Marker".utf8)))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let batch = try XCTUnwrap(json["batch"] as? [[String: Any]])
        XCTAssertEqual(batch.count, 1)
        let fields = try XCTUnwrap(batch.first?["properties"] as? [String: Any])
        XCTAssertEqual(fields["mute_sync"] as? Bool, true)
        XCTAssertNil(fields["call_mute_seen"])
        XCTAssertEqual(fields["meeting_app"] as? String, "zoom")
        XCTAssertEqual(fields["stop_kind"] as? String, "other")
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
