@testable import FluidVoice_Debug
import Foundation
import XCTest

@MainActor
final class MeetingLogExporterTests: XCTestCase {
    private let failure = "Meeting stop outcome=failed errorCode=NSPOSIXErrorDomain.28"
    private let detail = "Meeting microphone_mute state=muted"
    private var root: URL!
    private var profile: PrivateProfileSnapshot!

    override func setUp() async throws {
        try await super.setUp()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MeetingLogExporterTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let previous = PrivateProfileStorage.current
        let previousAdmitted = PrivateProfileStorage.acceptsNewWork
        self.addTeardownBlock { @MainActor in
            PrivateProfileStorage.select(previous)
            if !previousAdmitted { PrivateProfileStorage.closeAdmission() }
            try? FileManager.default.removeItem(at: root)
        }
        self.root = root
        self.profile = try self.selectProfile("first")
    }

    func testQueuedLinesSurviveRestartAndLeaveInOrderAfterSuccess() async throws {
        let server = LogServer()
        let first = self.makeExporter(server)
        await first.record(self.entry(self.detail, at: 1))
        await first.record(self.entry(self.failure, at: 2))

        let restarted = self.makeExporter(server)
        await restarted.flush()
        await restarted.flush()
        XCTAssertEqual(server.batches, [[
            "level=info event=microphone_mute state=muted app_version=0.6.0 build=90",
            "level=info event=stop outcome=failed error_domain=NSPOSIXErrorDomain error_code=28 app_version=0.6.0 build=90",
        ]])
        XCTAssertEqual(server.profileIDs, ["profile-id"])
    }

    func testUnavailableServerHoldsTheWholeQueueWithGrowingDelay() async {
        let statuses = [302, 401, 403, 404, 408, 429, 503].map { Result<Int, URLError>.success($0) }
        for outcome in [.failure(URLError(.notConnectedToInternet))] + statuses {
            let server = LogServer()
            server.outcome = outcome
            let exporter = self.makeExporter(server)
            await exporter.record(self.entry(self.failure, at: 1))
            await exporter.flush()
            XCTAssertEqual(server.batches.count, 1)

            await exporter.record(self.entry(self.detail, at: 2))
            await exporter.flush()
            XCTAssertEqual(server.batches.count, 1, "A newer line must not overtake the held batch")

            server.advance(MeetingLogExporter.interval)
            await exporter.flush()
            XCTAssertEqual(server.batches.count, 2)
            server.advance(MeetingLogExporter.interval)
            await exporter.flush()
            XCTAssertEqual(server.batches.count, 2, "The second delay is longer")

            server.outcome = .success(204)
            server.advance(MeetingLogExporter.interval)
            await exporter.flush()
            await exporter.flush()
            XCTAssertEqual(server.batches.count, 3)
            XCTAssertEqual(server.batches.last?.map { $0.contains("event=stop") }, [true, false])
        }
    }

    func testRefusedBatchIsDroppedAndTheNextOneIsSent() async {
        let server = LogServer()
        server.outcome = .success(400)
        let exporter = self.makeExporter(server, batchSize: 1)
        await exporter.record(self.entry(self.failure, at: 1))
        await exporter.record(self.entry(self.detail, at: 2))
        await exporter.flush()
        XCTAssertEqual(server.batches.map(\.count), [1, 1])
        server.outcome = .success(204)
        await exporter.flush()
        XCTAssertEqual(server.batches.count, 2)
    }

    func testDetailedChoiceKeepsFailuresAndRemovesQueuedDetails() async {
        let server = LogServer()
        let exporter = self.makeExporter(server)
        await exporter.record(self.entry(self.detail, at: 1))
        await exporter.record(self.entry(self.failure, at: 2))
        server.detailed = false
        await exporter.record(self.entry(self.detail, at: 3))
        // Switched back on before the exporter handles the opt-out.
        server.detailed = true
        await exporter.detailedAnalyticsChanged(to: false)
        await exporter.detailedAnalyticsChanged(to: true)
        await exporter.flush()
        XCTAssertEqual(server.batches.map { $0.map { $0.contains("event=stop") } }, [[true]])
    }

    func testDetailsQueuedBeforeARestartWithDetailsOffAreNotSent() async {
        let server = LogServer()
        await self.makeExporter(server).record(self.entry(self.detail, at: 1))
        server.detailed = false
        await self.makeExporter(server).flush()
        XCTAssertEqual(server.batches, [])
    }

    func testQueueKeepsTheNewestLinesWithinCountAndAge() async {
        let server = LogServer()
        let exporter = self.makeExporter(server, queueLimit: 2)
        for context in ["one", "two", "three"] {
            await exporter.record(self.entry("Meeting save outcome=failed context=\(context)", at: 1))
        }
        await exporter.flush()
        XCTAssertEqual(server.batches.first?.count, 2)
        XCTAssertEqual(server.batches.first?.contains { $0.contains("context=one") }, false)

        await exporter.record(self.entry(self.failure, at: 1))
        server.advance(MeetingLogExporter.maximumAge + 60)
        await exporter.flush()
        XCTAssertEqual(server.batches.count, 1)
    }

    func testLinesStayWithTheProfileThatWroteThem() async throws {
        let server = LogServer()
        let exporter = self.makeExporter(server)
        let firstProfile = try XCTUnwrap(self.profile)
        await exporter.record(self.entry(self.failure, at: 1))
        await exporter.suspendForProfileTransition()
        await exporter.record(self.entry(self.failure, at: 2))
        await exporter.flush()
        XCTAssertEqual(server.batches, [])

        self.profile = try self.selectProfile("second")
        await exporter.activateCurrentProfile()
        await exporter.record(MeetingLogEntry(date: server.date, level: "INFO", message: self.failure, profile: firstProfile))
        await exporter.flush()
        XCTAssertEqual(server.batches, [])

        PrivateProfileStorage.select(firstProfile)
        await exporter.flush()
        XCTAssertEqual(server.batches.map(\.count), [1])
    }

    func testFailuresAreLoggedLocallyWithCodesAndOnlyOnce() async throws {
        let server = LogServer()
        server.outcome = .success(503)
        let exporter = self.makeExporter(server)
        await exporter.record(self.entry(self.failure, at: 1))
        await exporter.flush()
        XCTAssertEqual(server.logged, ["Analytics upload outcome=failed queue=meeting_logs httpStatus=503"])

        self.profile = try self.selectProfile("blocked")
        try Data().write(to: self.root.appendingPathComponent("blocked/Analytics", isDirectory: false))
        await exporter.record(self.entry(self.failure, at: 1))
        await exporter.record(self.entry(self.failure, at: 2))
        XCTAssertEqual(server.logged.count, 2)
        XCTAssertTrue(server.logged.last?.hasPrefix("Analytics store outcome=failed queue=meeting_logs operation=record errorCode=") == true)
        XCTAssertFalse(server.logged.joined().contains(self.root.path))
        XCTAssertTrue(server.logged.allSatisfy { MeetingLogLine($0) == nil }, "Delivery failures must not feed the queue")
    }

    func testUnconfiguredBuildQueuesNothing() async {
        let server = LogServer()
        let exporter = self.makeExporter(server, config: AnalyticsLogConfig.from(info: [:]))
        await exporter.record(self.entry(self.failure, at: 1))
        await exporter.start()
        await exporter.flush()
        XCTAssertEqual(server.batches, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: self.profile.directory("Analytics").path))
    }

    func testRealLoggerFeedsTheQueueUntilStopped() async {
        let server = LogServer()
        let exporter = self.makeExporter(server)
        let export = MeetingLogExport(exporter: exporter)
        export.start()
        DebugLogger.shared.info(self.failure, source: "MeetingLogExporterTests")
        DebugLogger.shared.info("Unrelated private text", source: "MeetingLogExporterTests")
        await export.stop()
        DebugLogger.shared.info(self.failure, source: "MeetingLogExporterTests")
        await DebugLogger.shared.joinForProfileTransition()

        // The launch delivery may still be running, and then this call returns at once.
        for _ in 0..<1000 where server.batches.isEmpty {
            await exporter.flush()
            await Task.yield()
        }
        XCTAssertEqual(server.batches.joined().filter { $0.contains("event=stop") }.count, 1)
        XCTAssertFalse(server.batches.joined().contains { $0.contains("private") })
    }

    func testRequestIsAnAuthorizedLokiPushInTheProfileStream() throws {
        let config = self.config
        let items = [
            AnalyticsOutboxItem(id: "1", payload: try MeetingLogTransport.payload("level=info event=stop", at: Date(timeIntervalSince1970: 1_766_400_000.25))),
            AnalyticsOutboxItem(id: "2", payload: Data("not json".utf8)),
        ]
        let request = try MeetingLogTransport.request(items: items, profileID: "profile-id", config: config)
        XCTAssertEqual(request.url?.absoluteString, "https://logs.synthetic.invalid/loki/api/v1/push")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Basic " + Data("123456:glc_fixture".utf8).base64EncodedString())
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: [[String: Any]]])
        let stream = try XCTUnwrap(body["streams"]?.first)
        XCTAssertEqual(body["streams"]?.count, 1)
        XCTAssertEqual(stream["values"] as? [[String]], [["1766400000250000000", "level=info event=stop"]])
        let labels = try XCTUnwrap(stream["stream"] as? [String: String])
        XCTAssertEqual(Set(labels.keys), ["app", "app_bundle_id", "profile"])
        XCTAssertEqual(labels["app"], "pichi-voice")
        XCTAssertEqual(labels["profile"], "profile-id")
    }

    func testTrustedConfigurationRequiresAnalyticsAndAWriteToken() {
        let info: [String: Any] = [
            "PICHI_POSTHOG_ENABLED": "YES",
            "PICHI_POSTHOG_PROJECT_TOKEN": "phc_testfixture",
            "PICHI_POSTHOG_HOST": "https://eu.i.posthog.com",
            "PICHI_GRAFANA_LOKI_URL": "https://logs.synthetic.invalid",
            "PICHI_GRAFANA_LOKI_USER": "123456",
            "PICHI_GRAFANA_LOKI_TOKEN": "glc_fixture+/=",
        ]
        XCTAssertTrue(AnalyticsLogConfig.from(info: info).isConfigured)
        let invalid: [(String, String)] = [
            ("PICHI_POSTHOG_ENABLED", "NO"),
            ("PICHI_GRAFANA_LOKI_URL", ""),
            ("PICHI_GRAFANA_LOKI_URL", "http://logs.synthetic.invalid"),
            ("PICHI_GRAFANA_LOKI_URL", "https://logs.synthetic.invalid/other"),
            ("PICHI_GRAFANA_LOKI_USER", "someone"),
            ("PICHI_GRAFANA_LOKI_TOKEN", "$(PICHI_GRAFANA_LOKI_TOKEN)"),
            ("PICHI_GRAFANA_LOKI_TOKEN", "glsa_administrative"),
        ]
        for (key, value) in invalid {
            var modified = info
            modified[key] = value
            let config = AnalyticsLogConfig.from(info: modified)
            XCTAssertFalse(config.isConfigured, "\(key)=\(value)")
            XCTAssertNil(config.pushURL)
        }
    }

    private var config: AnalyticsLogConfig {
        AnalyticsLogConfig(host: "https://logs.synthetic.invalid", user: "123456", token: "glc_fixture")
    }

    private func selectProfile(_ name: String) throws -> PrivateProfileSnapshot {
        let directory = self.root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let profile = try PrivateProfileStorage.proposed(context: nil, generation: UUID(), legacyRootDirectory: directory)
        PrivateProfileStorage.select(profile)
        return PrivateProfileStorage.current
    }

    private func entry(_ message: String, at seconds: TimeInterval) -> MeetingLogEntry {
        MeetingLogEntry(date: LogServer.start.addingTimeInterval(seconds), level: "INFO", message: message, profile: self.profile)
    }

    private func makeExporter(
        _ server: LogServer,
        config: AnalyticsLogConfig? = nil,
        queueLimit: Int = 100,
        batchSize: Int = 50
    ) -> MeetingLogExporter {
        MeetingLogExporter(
            config: config ?? self.config,
            appVersion: "0.6.0",
            appBuild: "90",
            queueLimit: queueLimit,
            batchSize: batchSize,
            profileID: { "profile-id" },
            detailedEnabled: { server.detailed },
            send: { items, profileID, _ in try server.receive(items, profileID: profileID) },
            log: { server.appendLog($0) },
            now: { server.date }
        )
    }
}

private nonisolated final class LogServer: @unchecked Sendable {
    static let start = Date()

    private let lock = NSLock()
    private var storedOutcome: Result<Int, URLError> = .success(204)
    private var storedDetailed = true
    private var storedDate = LogServer.start.addingTimeInterval(10)
    private var storedBatches: [[String]] = []
    private var storedProfileIDs: [String] = []
    private var storedLog: [String] = []

    var outcome: Result<Int, URLError> {
        get { self.lock.withLock { self.storedOutcome } }
        set { self.lock.withLock { self.storedOutcome = newValue } }
    }

    var detailed: Bool {
        get { self.lock.withLock { self.storedDetailed } }
        set { self.lock.withLock { self.storedDetailed = newValue } }
    }

    var date: Date { self.lock.withLock { self.storedDate } }
    var batches: [[String]] { self.lock.withLock { self.storedBatches } }
    var profileIDs: [String] { self.lock.withLock { self.storedProfileIDs } }
    var logged: [String] { self.lock.withLock { self.storedLog } }

    func advance(_ seconds: TimeInterval) { self.lock.withLock { self.storedDate += seconds } }
    func appendLog(_ line: String) { self.lock.withLock { self.storedLog.append(line) } }

    func receive(_ items: [AnalyticsOutboxItem], profileID: String) throws -> Int {
        let lines = items.compactMap { (try? JSONSerialization.jsonObject(with: $0.payload) as? [String])?.last }
        return try self.lock.withLock {
            self.storedBatches.append(lines)
            self.storedProfileIDs.append(profileID)
            return try self.storedOutcome.get()
        }
    }
}
