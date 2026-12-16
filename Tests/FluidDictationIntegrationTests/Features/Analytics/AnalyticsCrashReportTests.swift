@testable import FluidVoice_Debug
import Foundation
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

    func testDetailedOptOutKeepsQueuedCrashesAndTheirIdentity() throws {
        let database = try self.makeDatabase()
        let date = Date(timeIntervalSince1970: 1_735_689_600)

        try database.recordCrash(self.report(identity: "first"), at: date)
        try database.recordOnboardingStarted(origin: .firstRun, at: date)
        try database.purgeDetailedAnalytics()
        try database.recordCrash(self.report(identity: "first"), at: date.addingTimeInterval(60))

        let names = try self.events(in: database).map(\.name)
        XCTAssertEqual(names.filter { $0 == AnalyticsEvent.appCrashed.rawValue }.count, 1)
        XCTAssertFalse(names.contains(AnalyticsEvent.onboardingStarted.rawValue))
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
            systemConfiguration: AnalyticsSystemConfiguration(ramGB: 24, chip: "Apple M3 Pro", osVersion: "macOS 15.6.1"),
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
