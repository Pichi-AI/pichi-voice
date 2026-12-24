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
            osVersion: "macOS 15.6.1",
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

/// The daily and the detailed report of one synthetic profile, each with its own choice, core and database.
/// Uploads fail before they reach a network, so every accepted event stays in its outbox.
final class AnalyticsTestReports: @unchecked Sendable {
    let defaults: UserDefaults
    private let suite = "PichiAnalyticsReports-\(UUID().uuidString)"
    private let directory: URL
    private let session: URLSession
    private var stores: [AnalyticsReport: AnalyticsIdentityStore] = [:]
    private var cores: [AnalyticsReport: AnalyticsCore] = [:]

    init() throws {
        self.defaults = try XCTUnwrap(UserDefaults(suiteName: self.suite))
        self.directory = FileManager.default.temporaryDirectory.appendingPathComponent(self.suite, isDirectory: true)
        try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OfflineAnalyticsUpload.self]
        self.session = URLSession(configuration: configuration)
        for report in [AnalyticsReport.daily, .detailed] {
            let store = AnalyticsIdentityStore(defaults: self.defaults, report: report)
            self.stores[report] = store
            self.cores[report] = AnalyticsCore(identity: store, storageURL: self.url(report), session: self.session, log: { _ in })
        }
    }

    deinit {
        self.session.invalidateAndCancel()
        self.defaults.removePersistentDomain(forName: self.suite)
        try? FileManager.default.removeItem(at: self.directory)
    }

    func store(_ report: AnalyticsReport) throws -> AnalyticsIdentityStore { try XCTUnwrap(self.stores[report]) }
    func core(_ report: AnalyticsReport) throws -> AnalyticsCore { try XCTUnwrap(self.cores[report]) }
    func url(_ report: AnalyticsReport) -> URL { self.directory.appendingPathComponent(report.databaseName) }

    func context(_ report: AnalyticsReport) throws -> AnalyticsContext {
        AnalyticsContext(
            config: AnalyticsConfig(postHogApiKey: "phc_test_fixture", postHogHost: "https://analytics.invalid"),
            distinctID: try XCTUnwrap(self.store(report).installID, "The report is switched on"),
            appVersion: "1.0",
            collectsBetaPerformance: false
        )
    }

    /// What `AnalyticsService.setEnabled` does with the switch of one report.
    func setEnabled(_ enabled: Bool, for report: AnalyticsReport) async throws {
        try self.store(report).setEnabled(enabled)
        try await self.core(report).bootstrap(context: enabled ? self.context(report) : nil)
    }

    /// Names of the events waiting in a report's outbox, oldest first. A report that never wrote has none.
    func queued(_ report: AnalyticsReport) throws -> [String] {
        let url = self.url(report)
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let database = try AnalyticsDatabase(url: url, distinctID: "test-reader", appVersion: "1.0")
        return try database.readyOutbox(limit: 100, at: .distantFuture).map { item in
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: item.payload) as? [String: Any])
            return try XCTUnwrap(object["event"] as? String)
        }
    }
}

private nonisolated final class OfflineAnalyticsUpload: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { self.client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
    override func stopLoading() {}
}
