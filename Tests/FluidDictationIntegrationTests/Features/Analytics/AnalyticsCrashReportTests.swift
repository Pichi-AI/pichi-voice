@testable import FluidVoice_Debug
import Foundation
import MetricKit
import XCTest

final class AnalyticsCrashReportTests: XCTestCase {
    private var temporaryDirectory: URL!

    override func setUpWithError() throws {
        self.temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AnalyticsCrashReportTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: self.temporaryDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: self.temporaryDirectory)
    }

    func testKnownCodesAreSentByName() {
        let report = AnalyticsCrashReport(
            identity: "a",
            machExceptionType: EXC_BAD_ACCESS,
            signalNumber: SIGSEGV,
            objcExceptionNames: [],
            applicationVersion: "1.6.10-beta.1",
            applicationBuild: "84"
        )

        XCTAssertEqual(report, AnalyticsCrashReport(
            identity: "a",
            exceptionType: "EXC_BAD_ACCESS",
            signal: "SIGSEGV",
            objcException: "none",
            appVersion: "1.6.10-beta.1",
            appBuild: "84"
        ))
    }

    func testUnknownCodesAndUnreviewedTextBecomeOther() {
        let report = AnalyticsCrashReport(
            identity: "a",
            machExceptionType: 999,
            signalNumber: 999,
            objcExceptionNames: ["AliceSmithPrivateProjectException", "Alice's weekly sync"],
            applicationVersion: "1.0 (/Users/alice/Build)",
            applicationBuild: ""
        )

        XCTAssertEqual(report.exceptionType, "other")
        XCTAssertEqual(report.signal, "other")
        XCTAssertEqual(report.objcException, "other")
        XCTAssertEqual(report.appVersion, "other")
        XCTAssertEqual(report.appBuild, "other")
    }

    func testMissingCodesAreSentAsNone() {
        let report = AnalyticsCrashReport(
            identity: "a",
            machExceptionType: nil,
            signalNumber: nil,
            objcExceptionNames: [],
            applicationVersion: "1.0",
            applicationBuild: "1"
        )

        XCTAssertEqual(report.exceptionType, "none")
        XCTAssertEqual(report.signal, "none")
        XCTAssertEqual(report.objcException, "none")
    }

    func testSystemObjectiveCExceptionIsSentByName() {
        let report = AnalyticsCrashReport(
            identity: "a",
            machExceptionType: EXC_CRASH,
            signalNumber: SIGABRT,
            objcExceptionNames: ["AliceSmithPrivateProjectException", NSExceptionName.invalidArgumentException.rawValue],
            applicationVersion: "1.0",
            applicationBuild: "1"
        )

        XCTAssertEqual(report.exceptionType, "EXC_CRASH")
        XCTAssertEqual(report.signal, "SIGABRT")
        XCTAssertEqual(report.objcException, "NSInvalidArgumentException")
    }

    func testLogLineCarriesOnlyCodes() {
        let line = AnalyticsCrashReportSubscriber.logLine(self.report(identity: "secret-identity"))

        XCTAssertEqual(
            line,
            "Crash report received exceptionType=EXC_BAD_ACCESS signal=SIGSEGV objcException=none appVersion=1.0 build=7"
        )
    }

    func testDiagnosticIsReducedToCodesAndALocalIdentity() {
        let diagnostic = FakeCrashDiagnostic(
            json: "/Users/alice/Projects/Secret/App.swift",
            objcExceptionName: NSExceptionName.rangeException.rawValue
        )

        let report = AnalyticsCrashReport(diagnostic)

        XCTAssertEqual(report.exceptionType, "EXC_BAD_ACCESS")
        XCTAssertEqual(report.signal, "SIGSEGV")
        XCTAssertEqual(report.objcException, "NSRangeException")
        XCTAssertEqual(report.appVersion, "1.0")
        XCTAssertEqual(report.appBuild, "7")
        XCTAssertEqual(report.identity.count, 64)
        XCTAssertFalse(report.identity.contains("alice"))
        XCTAssertEqual(report.identity, AnalyticsCrashReport(FakeCrashDiagnostic(json: diagnostic.json)).identity)
        XCTAssertNotEqual(report.identity, AnalyticsCrashReport(FakeCrashDiagnostic(json: "other crash")).identity)
    }

    func testDiagnosticWithoutObjectiveCExceptionSendsNone() {
        XCTAssertEqual(AnalyticsCrashReport(FakeCrashDiagnostic(json: "crash")).objcException, "none")
    }

    @MainActor
    func testReceivedCrashesAreRecordedInOrder() async {
        let recorded = expectation(description: "both crashes are recorded")
        recorded.expectedFulfillmentCount = 2
        var reports: [AnalyticsCrashReport] = []
        let subscriber = AnalyticsCrashReportSubscriber(
            register: { _ in XCTFail("receiving must not register") },
            delivered: { [] },
            record: { report, _ in
                reports.append(report)
                recorded.fulfill()
            }
        )

        subscriber.didReceive([
            FakeDiagnosticPayload(crashes: [FakeCrashDiagnostic(json: "first"), FakeCrashDiagnostic(json: "second")]),
            FakeDiagnosticPayload(crashes: nil),
        ])

        await fulfillment(of: [recorded], timeout: 5)
        XCTAssertEqual(reports.map(\.identity), [self.identity("first"), self.identity("second")])
    }

    @MainActor
    func testStartRegistersWithMetricKitOnce() {
        var registrations = 0
        let subscriber = AnalyticsCrashReportSubscriber(
            register: { _ in registrations += 1 },
            delivered: { [] },
            record: { _, _ in XCTFail("starting must not record") }
        )

        subscriber.start()
        subscriber.start()

        XCTAssertEqual(registrations, 1)
    }

    @MainActor
    func testProfileActivationRecordsOnlyCrashesThatWereNotStored() async {
        let delivered = FakeDiagnosticPayload(crashes: [
            FakeCrashDiagnostic(json: "stored"),
            FakeCrashDiagnostic(json: "dropped"),
        ])
        let received = expectation(description: "both crashes are offered on delivery")
        received.expectedFulfillmentCount = 2
        received.assertForOverFulfill = false
        var recorded: [String] = []
        let subscriber = AnalyticsCrashReportSubscriber(
            register: { _ in },
            delivered: { [delivered] },
            record: { report, stored in
                recorded.append(report.identity)
                if report.identity == self.identity("stored") { stored() }
                received.fulfill()
            }
        )
        subscriber.start()
        subscriber.didReceive([delivered])
        await fulfillment(of: [received], timeout: 5)

        subscriber.recordDeliveredAgain()

        XCTAssertEqual(recorded, [self.identity("stored"), self.identity("dropped"), self.identity("dropped")])
    }

    @MainActor
    func testDeliveredCrashesAreNotReadBeforeStart() {
        let subscriber = AnalyticsCrashReportSubscriber(
            register: { _ in },
            delivered: {
                XCTFail("MetricKit must not be read before the subscriber starts")
                return []
            },
            record: { _, _ in XCTFail("nothing was delivered") }
        )

        subscriber.recordDeliveredAgain()
    }

    func testEveryCrashIsQueuedOnceWithoutADailyLimit() throws {
        let database = try self.makeDatabase()
        let monday = Date(timeIntervalSince1970: 1_736_121_600)

        try database.recordCrash(self.report(identity: "first"), at: monday)
        try database.recordCrash(self.report(identity: "second"), at: monday.addingTimeInterval(60))
        try database.recordCrash(self.report(identity: "first"), at: monday.addingTimeInterval(120))

        let events = try self.events(in: database)
        XCTAssertEqual(events.map(\.name), Array(repeating: AnalyticsEvent.appCrashed.rawValue, count: 2))
    }

    func testCrashReportPassesTheUploadAllowlistWithoutItsIdentity() throws {
        let database = try self.makeDatabase()
        try database.recordCrash(self.report(identity: "secret-identity"), at: Date(timeIntervalSince1970: 1_736_121_600))
        let config = AnalyticsConfig.from(info: [
            "PICHI_POSTHOG_ENABLED": "YES",
            "PICHI_POSTHOG_PROJECT_TOKEN": "phc_testfixture",
            "PICHI_POSTHOG_HOST": "https://eu.i.posthog.com",
        ])

        let request = try AnalyticsUploadTransport.request(
            items: try database.readyOutbox(limit: 10, at: .distantFuture),
            config: config
        )

        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        let batch = try XCTUnwrap(body["batch"] as? [[String: Any]])
        XCTAssertEqual(batch.count, 1)
        XCTAssertEqual(batch.first?["event"] as? String, AnalyticsEvent.appCrashed.rawValue)
        let properties = try XCTUnwrap(batch.first?["properties"] as? [String: Any])
        XCTAssertEqual(properties["exception_type"] as? String, "EXC_BAD_ACCESS")
        XCTAssertEqual(properties["signal"] as? String, "SIGSEGV")
        XCTAssertEqual(properties["objc_exception"] as? String, "none")
        XCTAssertEqual(properties["crashed_app_version"] as? String, "1.0")
        XCTAssertEqual(properties["crashed_build"] as? String, "7")
        XCTAssertNil(try XCTUnwrap(request.httpBody).range(of: Data("secret-identity".utf8)))
    }

    func testDetailedOptOutKeepsQueuedCrashesAndTheirIdentity() async throws {
        let reports = try AnalyticsTestReports()
        let daily = try reports.context(.daily)
        let crash = self.report(identity: "first")

        let stored = try await reports.core(.daily).recordCrash(crash, context: daily)
        try await reports.core(.detailed).recordOnboardingStarted(origin: .firstRun, context: reports.context(.detailed))
        try await reports.setEnabled(false, for: .detailed)
        let storedAgain = try await reports.core(.daily).recordCrash(crash, context: daily)

        XCTAssertTrue(stored)
        XCTAssertTrue(storedAgain, "A crash that is already queued counts as stored")
        XCTAssertEqual(try reports.queued(.daily), [AnalyticsEvent.appCrashed.rawValue])
        XCTAssertEqual(try reports.queued(.detailed), [])
    }

    func testDailyOptOutRemovesQueuedCrashesAndStopsNewOnes() async throws {
        let reports = try AnalyticsTestReports()
        let daily = try reports.context(.daily)
        _ = try await reports.core(.daily).recordCrash(self.report(identity: "first"), context: daily)

        try await reports.setEnabled(false, for: .daily)
        let stored = try await reports.core(.daily).recordCrash(self.report(identity: "second"), context: daily)

        XCTAssertFalse(stored)
        XCTAssertEqual(try reports.queued(.daily), [])
    }

    private func identity(_ json: String) -> String {
        AnalyticsCrashReport(FakeCrashDiagnostic(json: json)).identity
    }

    private func report(identity: String) -> AnalyticsCrashReport {
        AnalyticsCrashReport(
            identity: identity,
            machExceptionType: EXC_BAD_ACCESS,
            signalNumber: SIGSEGV,
            objcExceptionNames: [],
            applicationVersion: "1.0",
            applicationBuild: "7"
        )
    }

    private func makeDatabase() throws -> AnalyticsDatabase {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        return try AnalyticsDatabase(
            url: self.temporaryDirectory.appendingPathComponent("analytics.sqlite3"),
            distinctID: "test-install-id",
            appVersion: "test",
            osVersion: "macOS 15.6.1",
            calendar: calendar
        )
    }

    private func events(in database: AnalyticsDatabase) throws -> [(name: String, properties: [String: Any])] {
        try database.readyOutbox(limit: 100, at: .distantFuture).map { item in
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: item.payload) as? [String: Any])
            return (try XCTUnwrap(object["event"] as? String), try XCTUnwrap(object["properties"] as? [String: Any]))
        }
    }
}

private nonisolated final class FakeDiagnosticPayload: MXDiagnosticPayload {
    private let crashes: [MXCrashDiagnostic]?

    init(crashes: [MXCrashDiagnostic]?) {
        self.crashes = crashes
        super.init()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var crashDiagnostics: [MXCrashDiagnostic]? { self.crashes }
}

private nonisolated final class FakeCrashDiagnostic: MXCrashDiagnostic {
    let json: String
    private let reason: FakeExceptionReason?

    init(json: String, objcExceptionName: String? = nil) {
        self.json = json
        self.reason = objcExceptionName.map { FakeExceptionReason(name: $0) }
        super.init()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var exceptionType: NSNumber? { NSNumber(value: EXC_BAD_ACCESS) }
    override var signal: NSNumber? { NSNumber(value: SIGSEGV) }
    override var exceptionReason: MXCrashDiagnosticObjectiveCExceptionReason? { self.reason }
    override var applicationVersion: String { "1.0" }
    override var metaData: MXMetaData { FakeMetaData() }
    override func jsonRepresentation() -> Data { Data(self.json.utf8) }
}

private nonisolated final class FakeExceptionReason: MXCrashDiagnosticObjectiveCExceptionReason {
    private let name: String

    init(name: String) {
        self.name = name
        super.init()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var exceptionName: String { self.name }
    override var exceptionType: String { "Alice's private type" }
}

private nonisolated final class FakeMetaData: MXMetaData {
    override var applicationBuildVersion: String { "7" }
}
