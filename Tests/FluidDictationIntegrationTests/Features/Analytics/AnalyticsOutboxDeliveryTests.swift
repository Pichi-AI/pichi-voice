@testable import FluidVoice_Debug
import Foundation
import SQLite3
import XCTest

/// Pichi outbox delivery: rows this build cannot send leave with their batch
/// instead of failing it. Kept apart from the parent's AnalyticsDatabaseTests.
final class AnalyticsOutboxDeliveryTests: XCTestCase {
    private var temporaryDirectory: URL!

    override func setUpWithError() throws {
        self.temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FluidVoiceAnalyticsTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: self.temporaryDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: self.temporaryDirectory)
    }

    func testUndeliverableRowsDoNotHoldBackTheirBatchAndLeaveWithIt() throws {
        let url = self.temporaryDirectory.appendingPathComponent("analytics.sqlite3")
        let database = try self.makeDatabase(url: url)
        let firstDay = Date(timeIntervalSince1970: 1_735_689_600) // 2025-01-01 UTC
        for day in 0..<3 {
            try database.recordActivity(.app, at: firstDay.addingTimeInterval(Double(day) * 86_400))
        }
        // Recording a day summarizes the days before it; summarize the last day too.
        try database.finalizeDays(before: firstDay.addingTimeInterval(3 * 86_400))
        // Older rows sort first, so they share the batch with every valid row.
        try self.insertUndeliverableOutboxRows(url: url, createdAt: firstDay.addingTimeInterval(-86_400))
        let now = firstDay.addingTimeInterval(30 * 86_400)
        let items = try database.readyOutbox(limit: 50, at: now)
        XCTAssertEqual(items.count, 6)

        let request = try AnalyticsUploadTransport.request(
            items: items, config: AnalyticsConfig(postHogApiKey: "phc_fixture", postHogHost: "https://synthetic.invalid")
        )
        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        let batch = try XCTUnwrap(body["batch"] as? [[String: Any]])
        XCTAssertEqual(batch.map { $0["event"] as? String }, Array(repeating: AnalyticsEvent.dailySummary.rawValue, count: 3))

        try database.completeUpload(ids: items.map(\.id), status: 200, at: now)
        XCTAssertFalse(try database.hasPendingOutboxItems())
    }

    func testBatchWithNothingDeliverableIsAcknowledgedWithoutARequest() async throws {
        let url = self.temporaryDirectory.appendingPathComponent("analytics.sqlite3")
        let database = try self.makeDatabase(url: url)
        let now = Date(timeIntervalSince1970: 1_735_689_600)
        // Activity rows wait for the end of their week; these are from an earlier week.
        try self.insertUndeliverableOutboxRows(url: url, createdAt: now.addingTimeInterval(-30 * 86_400))
        let items = try database.readyOutbox(limit: 50, at: now)
        XCTAssertEqual(items.count, 3)

        // The .invalid host cannot resolve: only a batch that skips the network returns a status.
        let status = try await AnalyticsUploadTransport.send(
            items: items, config: AnalyticsConfig(postHogApiKey: "phc_fixture", postHogHost: "https://synthetic.invalid")
        )
        XCTAssertEqual(status, 204)
        // Installation analytics keeps rejected rows; a handled batch still leaves the outbox.
        try database.completeUpload(ids: items.map(\.id), status: status, at: now, keepRejected: true)
        XCTAssertFalse(try database.hasPendingOutboxItems())
    }

    /// Rows another build could leave behind: an event this build no longer approves,
    /// a payload that is not JSON, and an installation event without its guest flag.
    private func insertUndeliverableOutboxRows(url: URL, createdAt: Date) throws {
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &connection), SQLITE_OK)
        defer { sqlite3_close(connection) }
        let installationID = UUID().uuidString.lowercased()
        let rows: [(String, String, String)] = [
            ("legacy-event", "retired_daily_summary",
             #"{"event":"retired_daily_summary","properties":{"distinct_id":"test-install-id"}}"#),
            ("corrupt-payload", AnalyticsEvent.activeUser.rawValue, "not json"),
            ("installation-without-flag", AnalyticsEvent.installationFirstLaunch.rawValue,
             #"{"event":"installation_first_launch","properties":{"distinct_id":"\#(installationID)"}}"#),
        ]
        for (offset, row) in rows.enumerated() {
            let sql = "INSERT INTO outbox (event_id, event_name, payload, created_at) VALUES ('\(row.0)', '\(row.1)', "
                + "CAST('\(row.2)' AS BLOB), \(createdAt.timeIntervalSince1970 + Double(offset)))"
            XCTAssertEqual(sqlite3_exec(connection, sql, nil, nil, nil), SQLITE_OK)
        }
    }

    /// The same database setup as AnalyticsDatabaseTests: UTC weeks that start on Monday.
    private func makeDatabase(url: URL) throws -> AnalyticsDatabase {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        calendar.firstWeekday = 2
        return try AnalyticsDatabase(
            url: url,
            distinctID: "test-install-id",
            appVersion: "test",
            systemConfiguration: AnalyticsSystemConfiguration(
                ramGB: 24,
                chip: "Apple M3 Pro",
                osVersion: "macOS 15.6.1"
            ),
            calendar: calendar
        )
    }
}
