@testable import FluidVoice_Debug
import Foundation
import os
import XCTest

/// Pichi: a change of the private profile closes both reports of the old profile, and the next one opens its own.
@MainActor
final class AnalyticsProfileTransitionTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("AnalyticsProfileTransition-\(UUID().uuidString)", isDirectory: true)
    private var original: PrivateProfileSnapshot?
    private var domain: String?

    override func setUp() async throws {
        try FileManager.default.createDirectory(at: self.root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let original {
            await AnalyticsService.shared.suspendForProfileTransition()
            PrivateProfileStorage.select(original)
            AnalyticsService.shared.activateCurrentProfile()
        }
        if let domain { UserDefaults.standard.removePersistentDomain(forName: domain) }
        try? FileManager.default.removeItem(at: self.root)
    }

    /// Opens a new account in place of the current one, as a sign-in does.
    private func openAccount() async throws -> URL {
        let identity = AccountIdentity(issuer: "https://synthetic.invalid/analytics", subject: self.root.lastPathComponent, internalUserID: "synthetic")
        let context = AccountContext(identity: identity, organizationID: nil, workspaceID: nil, generation: UUID())
        let profile = try PrivateProfileStorage.proposed(context: context, generation: UUID(), legacyRootDirectory: self.root)
        self.original = PrivateProfileStorage.current
        self.domain = AppBrand.storageNamespace + ".private-profile." + profile.id
        await AnalyticsService.shared.suspendForProfileTransition()
        PrivateProfileStorage.select(profile)
        return profile.directory("Analytics")
    }

    private func wait(_ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline, !condition() { try? await Task.sleep(for: .milliseconds(20)) }
        return condition()
    }

    private func waiting(in database: AnalyticsDatabase) throws -> Int {
        try database.readyOutbox(limit: 10, at: .distantFuture).count
    }

    func testTheNextProfileFinishesTheCleanupItOwes() async throws {
        let folder = try await self.openAccount()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let reports = try AnalyticsDatabase(url: folder.appendingPathComponent(AnalyticsReport.detailed.databaseName), distinctID: "synthetic", appVersion: "1")
        try reports.recordOnboardingStarted(origin: .firstRun, at: Date())
        XCTAssertEqual(try self.waiting(in: reports), 1)
        XCTAssertNotNil(AnalyticsIdentityStore.daily.installID, "A new account shares both reports")
        AnalyticsIdentityStore.shared.setEnabled(false)

        // While no profile is open a switch changes nothing and nothing is written.
        AnalyticsService.shared.setEnabled(true, for: .detailed)
        XCTAssertNil(AnalyticsIdentityStore.shared.installID)
        XCTAssertTrue(AnalyticsIdentityStore.shared.needsPurge)

        AnalyticsService.shared.activateCurrentProfile()
        let isClean = await self.wait { !AnalyticsIdentityStore.shared.needsPurge }
        XCTAssertTrue(isClean, "Opening the profile finishes its cleanup")
        XCTAssertEqual(try self.waiting(in: reports), 0, "The report from before the opt-out is gone")
        XCTAssertNotNil(AnalyticsIdentityStore.daily.installID, "The other report stays on")
    }

    /// Without a destination nothing is kept either, and a crash stays unreported, so a later version can still tell of it.
    func testABuildWithoutADestinationStoresNothing() async throws {
        try XCTSkipIf(AnalyticsConfig.fromBundle().isConfigured, "This build sends reports")
        let folder = try await self.openAccount()
        let service = AnalyticsService.shared
        service.activateCurrentProfile()
        var isCrashStored = false
        service.recordCrash(AnalyticsCrashReport(identity: "synthetic", exceptionType: "1", signal: "11", objcException: "", appVersion: "1", appBuild: "1")) {
            isCrashStored = true
        }
        service.recordError(area: .meetingStart, code: AnalyticsErrorCode(domain: "MeetingCaptureError", code: "microphoneUnavailable"))
        service.recordMeetingEvent { _, _ in XCTFail("There is no report to write to") }
        // The cleanups come after the records above, so when they are done, those are done too.
        for report in [AnalyticsReport.daily, .detailed] { service.setEnabled(false, for: report) }
        let isDone = await self.wait { !AnalyticsIdentityStore.daily.needsPurge && !AnalyticsIdentityStore.shared.needsPurge }
        XCTAssertTrue(isDone)
        await service.suspendForProfileTransition()
        XCTAssertFalse(isCrashStored)
        // Switching a report off keeps its request in a file here until the cleanup. The folder may stay, but empty.
        let isFolder = FileManager.default.fileExists(atPath: folder.path)
        let left = isFolder ? try FileManager.default.subpathsOfDirectory(atPath: folder.path) : []
        XCTAssertEqual(left, [], "No database, none of its side files and no request is left")
    }

    /// An upload that gets no answer must not hold up a sign-out. Its report stays with the old profile.
    func testAnUploadWithoutAnAnswerEndsWithTheProfile() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: self.root.lastPathComponent))
        defer { defaults.removePersistentDomain(forName: self.root.lastPathComponent) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [UnansweredUpload.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let store = AnalyticsIdentityStore(defaults: defaults, report: .daily)
        let url = self.root.appendingPathComponent("reports.sqlite3")
        let core = AnalyticsCore(identity: store, storageURL: url, session: session, log: { _ in })
        let context = try self.context(for: store)
        let isStored = await core.recordError(area: .meetingStart, code: AnalyticsErrorCode(domain: "MeetingCaptureError", code: "microphoneUnavailable"), context: context)
        XCTAssertTrue(isStored)

        UnansweredUpload.started.withLock { $0 = false }
        let upload = Task { await core.flushIfNeeded() }
        let isSending = await self.wait { UnansweredUpload.started.withLock { $0 } }
        XCTAssertTrue(isSending)
        let start = Date()
        await core.suspendForProfileTransition()
        XCTAssertLessThan(Date().timeIntervalSince(start), 10, "The upload is cancelled, not awaited")
        await upload.value
        let reader = try AnalyticsDatabase(url: url, distinctID: "reader", appVersion: "1")
        XCTAssertEqual(try self.waiting(in: reader), 1, "The report is sent when its profile is open again")
    }

    func testAReportThatCannotBeWrittenIsLoggedAndNotCountedAsStored() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: self.root.lastPathComponent))
        defer { defaults.removePersistentDomain(forName: self.root.lastPathComponent) }
        let store = AnalyticsIdentityStore(defaults: defaults, report: .daily)
        // A folder where the database file belongs.
        let url = self.root.appendingPathComponent("folder", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let lines = OSAllocatedUnfairLock(initialState: [String]())
        let core = AnalyticsCore(identity: store, storageURL: url, log: { line in lines.withLock { $0.append(line) } })
        let context = try self.context(for: store)
        let isStored = await core.recordError(area: .meetingStart, code: AnalyticsErrorCode(domain: "MeetingCaptureError", code: "microphoneUnavailable"), context: context)
        XCTAssertFalse(isStored)
        await core.recordActivity(context: context)
        let logged = lines.withLock { $0 }
        XCTAssertEqual(logged.count, 2, "\(logged)")
        XCTAssertTrue(logged.allSatisfy { $0.hasPrefix("Analytics store outcome=failed queue=profile operation=record errorCode=") }, "\(logged)")
    }

    private func context(for store: AnalyticsIdentityStore) throws -> AnalyticsContext {
        AnalyticsContext(
            config: AnalyticsConfig(postHogApiKey: "phc_test_fixture", postHogHost: "https://analytics.invalid"),
            distinctID: try XCTUnwrap(store.installID), appVersion: "1", collectsBetaPerformance: false
        )
    }
}

/// Accepts a request and never answers it.
private nonisolated final class UnansweredUpload: URLProtocol {
    static let started = OSAllocatedUnfairLock(initialState: false)

    override class func canInit(with _: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { Self.started.withLock { $0 = true } }
    override func stopLoading() {}
}
