@testable import FluidVoice_Debug
import Foundation
import XCTest

final class AnalyticsTestOutbox {
    let database: AnalyticsDatabase
    private let directory: URL

    init() throws {
        self.directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PichiAnalyticsTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        calendar.firstWeekday = 2
        self.database = try AnalyticsDatabase(
            url: self.directory.appendingPathComponent("analytics.sqlite3"),
            distinctID: "test-install-id",
            appVersion: "test",
            systemConfiguration: AnalyticsSystemConfiguration(ramGB: 24, chip: "Apple M3 Pro", osVersion: "macOS 15.6.1"),
            calendar: calendar
        )
    }

    deinit {
        try? FileManager.default.removeItem(at: self.directory)
    }

    func events(at date: Date = .distantFuture) throws -> [(name: String, properties: [String: Any])] {
        try self.database.readyOutbox(limit: 100, at: date).map { item in
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: item.payload) as? [String: Any])
            let name = try XCTUnwrap(object["event"] as? String)
            let properties = try XCTUnwrap(object["properties"] as? [String: Any])
            return (name, properties)
        }
    }

    func uploadedBatch(at date: Date = .distantFuture) throws -> [[String: Any]] {
        let config = AnalyticsConfig.from(info: [
            "PICHI_POSTHOG_ENABLED": "YES",
            "PICHI_POSTHOG_PROJECT_TOKEN": "phc_testfixture",
            "PICHI_POSTHOG_HOST": "https://eu.i.posthog.com",
        ])
        let request = try AnalyticsUploadTransport.request(
            items: try self.database.readyOutbox(limit: 10, at: date),
            config: config
        )
        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        return try XCTUnwrap(body["batch"] as? [[String: Any]])
    }
}
