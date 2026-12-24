import Foundation
import SQLite3

/// The real report cores, identity stores, databases and private profile storage, joined the way
/// `AnalyticsService` joins them. Only the transport, the failure log and the unrelated settings are doubles.
nonisolated enum AppBrand {
    static let storageNamespace = SyntheticPreferences.namespace
    static let keychainService = SyntheticPreferences.suiteName("keychain")
    static let applicationSupportDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent("SyntheticAnalyticsProfiles-" + UUID().uuidString)
    static let temporaryDirectory = applicationSupportDirectory.appendingPathComponent("Temporary")
    static func logsDirectory(in base: URL, storageNamespace: String) -> URL {
        applicationSupportDirectory.appendingPathComponent("GuestLogs")
    }
}

@MainActor final class SettingsStore {
    static let shared = SettingsStore()
    var analyticsOnboardingOrigin: AnalyticsOnboardingOrigin { .firstRun }
}

/// Uploads fail as they do offline until a check holds one. A held upload ignores cancellation until it is released.
actor SyntheticUploadGate {
    static let shared = SyntheticUploadGate()
    private var answer: Int?
    private(set) var started = false
    private var waiting: CheckedContinuation<Void, Never>?

    func hold(answering status: Int) {
        self.answer = status
        self.started = false
    }

    func send() async throws -> Int {
        guard let answer else { throw URLError(.notConnectedToInternet) }
        self.started = true
        await withCheckedContinuation { self.waiting = $0 }
        return answer
    }

    func release() {
        self.answer = nil
        self.started = false
        self.waiting?.resume()
        self.waiting = nil
    }
}

nonisolated enum AnalyticsUploadTransport {
    static let session = AnalyticsUploadTransport.makeSession()
    static func makeSession() -> URLSession { URLSession(configuration: .ephemeral) }
    static func send(
        items: [AnalyticsOutboxItem],
        config: AnalyticsConfig,
        session: URLSession = AnalyticsUploadTransport.session,
        isStillAllowed: @Sendable () -> Bool = { true }
    ) async throws -> Int {
        try await SyntheticUploadGate.shared.send()
    }
}

nonisolated enum AnalyticsFailureLog {
    enum Queue: String { case profile, installation }
    static let write: @Sendable (String) -> Void = { _ in }
    static func store(_ queue: Queue, operation: String, _ error: any Error) -> String? {
        error is CancellationError ? nil : "store:\(queue.rawValue):\(operation)"
    }
    static func upload(_ queue: Queue, _ result: Result<Int, any Error>) -> String? {
        switch result {
        case let .success(status): (200..<300).contains(status) ? nil : "upload:\(queue.rawValue):\(status)"
        case let .failure(error): error is CancellationError ? nil : "upload:\(queue.rawValue):error"
        }
    }
}

nonisolated final class SyntheticFailureLines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    var all: [String] { self.lock.withLock { self.lines } }
    func append(_ line: String) { self.lock.withLock { self.lines.append(line) } }
}

@MainActor final class Completion { var finished = false }

/// The daily and the detailed report of the selected profile. Opening the same account again is a restart.
@MainActor struct ProfileReports {
    let profile: PrivateProfileSnapshot
    let stores: [AnalyticsReport: AnalyticsIdentityStore]
    let cores: [AnalyticsReport: AnalyticsCore]

    init(_ profile: PrivateProfileSnapshot, log: @escaping @Sendable (String) -> Void = { _ in }) {
        PrivateProfileStorage.select(profile)
        self.profile = profile
        let stores: [AnalyticsReport: AnalyticsIdentityStore] = [.daily: .daily, .detailed: .shared]
        self.stores = stores
        self.cores = stores.mapValues { store in
            AnalyticsCore(identity: store, storageURL: Self.url(store.report, of: profile), log: log)
        }
    }

    static func url(_ report: AnalyticsReport, of profile: PrivateProfileSnapshot) -> URL {
        profile.directory("Analytics").appendingPathComponent(report.databaseName)
    }

    /// Nil while the report is switched off or the profile is hidden.
    func context(_ report: AnalyticsReport) -> AnalyticsContext? {
        self.stores[report]?.installID.map {
            AnalyticsContext(config: .init(postHogApiKey: "phc_synthetic_test", postHogHost: "https://synthetic.invalid"),
                             distinctID: $0, appVersion: "1.0", collectsBetaPerformance: false)
        }
    }

    /// The outbox of one report, as IDs of the installations its rows were written for.
    func rows(_ report: AnalyticsReport) throws -> [String] {
        let url = Self.url(report, of: self.profile)
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else { throw NSError(domain: "read-db", code: 1) }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        let query = "SELECT json_extract(CAST(payload AS TEXT), '$.properties.distinct_id') FROM outbox ORDER BY created_at, rowid"
        guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK else { throw NSError(domain: "read-outbox", code: 1) }
        defer { sqlite3_finalize(statement) }
        var ids: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW { ids.append(sqlite3_column_text(statement, 0).map { String(cString: $0) } ?? "") }
        return ids
    }

    func suspend() async { for core in self.cores.values { await core.suspendForProfileTransition() } }
}

@main @MainActor struct AnalyticsPrivateProfileTests {
    static var checks = 0
    static func require(_ value: @autoclosure () throws -> Bool, _ name: String) throws {
        self.checks += 1
        if try !value() { throw NSError(domain: name, code: 1) }
    }

    static func uploadStarted() async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < deadline {
            if await SyntheticUploadGate.shared.started { return true }
            await Task.yield()
        }
        return false
    }

    static func account(_ subject: String) throws -> PrivateProfileSnapshot {
        let context = AccountContext(identity: .init(issuer: "https://issuer.invalid", subject: "synthetic-" + subject, internalUserID: subject),
                                     organizationID: "org", workspaceID: "workspace", generation: UUID())
        return try PrivateProfileStorage.proposed(context: context, generation: UUID(),
                                                  legacyRootDirectory: AppBrand.applicationSupportDirectory)
    }

    static func crash(_ identity: String) -> AnalyticsCrashReport {
        .init(identity: identity, exceptionType: "EXC_BAD_ACCESS", signal: "SIGSEGV", objcException: "none", appVersion: "1.0", appBuild: "1")
    }

    static func main() async throws {
        try FileManager.default.createDirectory(at: AppBrand.applicationSupportDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: AppBrand.applicationSupportDirectory) }
        let first = try await self.hiddenProfileStopsReporting()
        try await self.reportsStayWithTheirProfile(first)
        try await self.optOutDeletesDetailsAndKeepsTheDailyReport()
        try await self.quickOptInAndRestartStillDeleteTheOldDetails(leaving: first)
        try await self.rejectedUploadIsLogged()
        try await self.errorsAndCrashesGoWithTheDailyReport()
        print("Analytics private profiles: \(self.checks) checks of hidden profiles, opt-outs and queues passed; transport is inert")
    }

    private static func hiddenProfileStopsReporting() async throws -> ProfileReports {
        let reports = ProfileReports(try self.account("first"))
        guard let daily = reports.cores[.daily], let detailed = reports.cores[.detailed],
              let dailyContext = reports.context(.daily), let detailedContext = reports.context(.detailed)
        else { throw NSError(domain: "new-profile-shares-both-reports", code: 1) }
        await daily.recordActivity(context: dailyContext)
        try self.require(try reports.rows(.daily) == [dailyContext.distinctID] && reports.rows(.detailed).isEmpty, "daily-ping-stays-in-its-own-file")
        await detailed.recordOnboardingStarted(origin: .firstRun, context: detailedContext)
        try self.require(try reports.rows(.detailed) == [detailedContext.distinctID], "details-stay-in-their-own-file")
        try self.require(dailyContext.distinctID != detailedContext.distinctID, "reports-have-unrelated-ids")

        await SyntheticUploadGate.shared.hold(answering: 200)
        let upload = Task { await detailed.bootstrap(context: detailedContext) }
        let started = await self.uploadStarted()
        try self.require(started, "synthetic-upload-started")
        PrivateProfileStorage.conceal(generation: UUID())
        await daily.recordActivity(context: dailyContext)
        let lateError = await daily.recordError(area: .meetingStart, code: .init(domain: "MeetingCaptureError", code: "late"), context: dailyContext)
        await detailed.recordUsage(mode: .command, transcriptionModel: nil, aiModel: nil, context: detailedContext)
        await detailed.recordOnboardingStarted(origin: .manualRestart, context: detailedContext)
        try self.require(!lateError && (try reports.rows(.daily)).count == 1 && (try reports.rows(.detailed)).count == 1, "hidden-profile-records-nothing")

        let completion = Completion()
        let transition = Task { await reports.suspend(); completion.finished = true }
        try await Task.sleep(for: .milliseconds(20))
        try self.require(!completion.finished, "transition-waits-for-an-upload-that-ignores-cancellation")
        await SyntheticUploadGate.shared.release()
        await transition.value
        await upload.value
        try self.require(completion.finished && (try reports.rows(.detailed)).count == 1, "late-upload-is-not-acknowledged")
        return reports
    }

    private static func reportsStayWithTheirProfile(_ first: ProfileReports) async throws {
        let second = ProfileReports(try self.account("second"))
        guard let context = second.context(.daily), let core = second.cores[.daily], let retired = first.cores[.daily] else {
            throw NSError(domain: "second-profile-reports", code: 1)
        }
        await core.recordActivity(context: context)
        try self.require(try second.rows(.daily) == [context.distinctID] && first.rows(.daily).count == 1, "queues-are-not-copied-or-retargeted")
        let before = try first.rows(.daily)
        await retired.recordActivity(context: context)
        let retiredCrash = await retired.recordCrash(self.crash("retired"), context: context)
        try self.require(!retiredCrash && (try first.rows(.daily)) == before && (try second.rows(.daily)).count == 1, "retired-core-cannot-reopen-its-file")
        await second.suspend()
    }

    private static func optOutDeletesDetailsAndKeepsTheDailyReport() async throws {
        let reports = ProfileReports(try self.account("opt-out"))
        guard let daily = reports.cores[.daily], let detailed = reports.cores[.detailed], let store = reports.stores[.detailed],
              let dailyContext = reports.context(.daily), let old = reports.context(.detailed)
        else { throw NSError(domain: "opt-out-profile-reports", code: 1) }
        await daily.recordActivity(context: dailyContext)
        await detailed.recordOnboardingStarted(origin: .firstRun, context: old)
        await SyntheticUploadGate.shared.hold(answering: 200)
        let upload = Task { await detailed.bootstrap(context: old) }
        let started = await self.uploadStarted()
        try self.require(started, "details-upload-in-flight-before-opt-out")
        store.setEnabled(false)
        await detailed.recordOnboardingStarted(origin: .manualRestart, context: old)
        try self.require(try reports.rows(.detailed).count == 1, "no-details-are-added-after-opt-out")
        await detailed.bootstrap(context: nil)
        try self.require(try reports.rows(.detailed).isEmpty && !store.needsPurge, "opt-out-deletes-details-while-an-upload-is-in-flight")
        await SyntheticUploadGate.shared.release()
        await upload.value
        await detailed.recordOnboardingStarted(origin: .manualRestart, context: old)
        try self.require(try reports.rows(.detailed).isEmpty, "late-work-does-not-bring-details-back")
        try self.require(try reports.rows(.daily) == [dailyContext.distinctID], "opt-out-of-details-keeps-the-daily-report")
        await reports.suspend()
    }

    private static func quickOptInAndRestartStillDeleteTheOldDetails(leaving untouched: ProfileReports) async throws {
        let untouchedRows = try untouched.rows(.detailed)
        let reports = ProfileReports(try self.account("restart"))
        guard let detailed = reports.cores[.detailed], let store = reports.stores[.detailed], let old = reports.context(.detailed) else {
            throw NSError(domain: "restart-profile-reports", code: 1)
        }
        await detailed.recordOnboardingStarted(origin: .firstRun, context: old)
        store.setEnabled(false)
        store.setEnabled(true)
        guard let renewed = reports.context(.detailed) else { throw NSError(domain: "report-is-on-again", code: 1) }
        try self.require(renewed.distinctID != old.distinctID, "opting-in-again-starts-a-new-id")
        await detailed.recordOnboardingStarted(origin: .manualRestart, context: renewed)
        try self.require(try reports.rows(.detailed) == [renewed.distinctID], "old-details-are-deleted-before-new-ones-are-recorded")

        store.setEnabled(false)
        PrivateProfileStorage.conceal(generation: UUID())
        await reports.suspend()
        try self.require(try reports.rows(.detailed).count == 1, "app-quits-before-the-cleanup")
        let reopened = ProfileReports(try self.account("restart"))
        try self.require(reopened.stores[.detailed]?.needsPurge == true && reopened.context(.detailed) == nil, "cleanup-is-still-owed-after-a-restart")
        await reopened.cores[.detailed]?.bootstrap(context: nil)
        try self.require(try reopened.rows(.detailed).isEmpty && reopened.stores[.detailed]?.needsPurge == false, "restart-finishes-the-cleanup")
        try self.require(try untouched.rows(.detailed) == untouchedRows && !untouchedRows.isEmpty, "cleanup-touches-only-its-own-profile")
        await reopened.suspend()
    }

    private static func rejectedUploadIsLogged() async throws {
        let lines = SyntheticFailureLines()
        let reports = ProfileReports(try self.account("rejected")) { lines.append($0) }
        guard let detailed = reports.cores[.detailed], let context = reports.context(.detailed) else {
            throw NSError(domain: "rejected-profile-reports", code: 1)
        }
        await detailed.recordOnboardingStarted(origin: .firstRun, context: context)
        await SyntheticUploadGate.shared.hold(answering: 503)
        let upload = Task { await detailed.flushIfNeeded() }
        let started = await self.uploadStarted()
        await SyntheticUploadGate.shared.release()
        await upload.value
        try self.require(started && lines.all == ["upload:profile:503"], "rejected-upload-is-logged started=\(started) lines=\(lines.all)")
        try self.require(try reports.rows(.detailed).count == 1, "rejected-upload-is-kept-for-a-retry")
        await reports.suspend()
    }

    private static func errorsAndCrashesGoWithTheDailyReport() async throws {
        let reports = ProfileReports(try self.account("errors"))
        guard let daily = reports.cores[.daily], let store = reports.stores[.daily], let context = reports.context(.daily) else {
            throw NSError(domain: "error-profile-reports", code: 1)
        }
        reports.stores[.detailed]?.setEnabled(false)
        await reports.cores[.detailed]?.bootstrap(context: nil)
        let errorStored = await daily.recordError(area: .meetingStart, code: .init(domain: "MeetingCaptureError", code: "microphoneUnavailable"), context: context)
        let crashStored = await daily.recordCrash(self.crash("synthetic-crash"), context: context)
        try self.require(errorStored && crashStored && (try reports.rows(.daily)).count == 2, "errors-and-crashes-do-not-need-detailed-analytics")
        let repeated = await daily.recordCrash(self.crash("synthetic-crash"), context: context)
        try self.require(repeated && (try reports.rows(.daily)).count == 2, "repeated-crash-is-stored-once")
        let misdirected = await reports.cores[.detailed]?.recordCrash(self.crash("misdirected"), context: context)
        try self.require(misdirected == false && (try reports.rows(.detailed)).isEmpty, "crashes-never-enter-the-detailed-report")

        store.setEnabled(false)
        let refused = await daily.recordCrash(self.crash("after-opt-out"), context: context)
        try self.require(!refused && (try reports.rows(.daily)).count == 2, "daily-opt-out-stops-errors-and-crashes")
        await daily.bootstrap(context: nil)
        try self.require(try reports.rows(.daily).isEmpty, "daily-opt-out-deletes-what-was-waiting")

        store.setEnabled(true)
        guard let renewed = reports.context(.daily) else { throw NSError(domain: "daily-report-is-on-again", code: 1) }
        PrivateProfileStorage.conceal(generation: UUID())
        let suspended = await daily.recordCrash(self.crash("suspended"), context: renewed)
        try self.require(!suspended && (try reports.rows(.daily)).isEmpty, "hidden-profile-stores-no-crash")
        await reports.suspend()
    }
}
