import Foundation

/// Typed API for low-volume analytics.
final class AnalyticsService {
    static let shared = AnalyticsService()

    // Pichi: both reports belong to the open private profile. Activating the next profile replaces them.
    private var core = AnalyticsService.makeCore(.detailed)
    private var daily = AnalyticsService.makeCore(.daily)
    private var suspended = false
    private var submissions: [UUID: Task<Void, Never>] = [:]
    lazy var installation = InstallationAnalytics(
        databaseURL: AppBrand.applicationSupportDirectory
            .appendingPathComponent("Analytics/installation-v1.sqlite3"),
        config: AnalyticsConfig.fromBundle(),
        appVersion: Self.appVersion
    )
    var installationLaunchMode: Bool?
    var installationSequence = 0

    private init() {}

    func bootstrap() {
        self.bootstrap(.daily)
        self.bootstrap(.detailed)
    }

    private func bootstrap(_ report: AnalyticsReport) {
        let context = report.store.installID.map { Self.context(installID: $0) }
        self.enqueue(report) { core in
            await core.bootstrap(context: context)
        }
    }

    func setEnabled(_ enabled: Bool, for report: AnalyticsReport) {
        guard !self.suspended else { return }
        report.store.setEnabled(enabled)
        self.bootstrap(report)
    }

    func recordAppActivity() {
        self.submit(to: .daily) { core, context in
            await core.recordActivity(context: context)
        }
    }

    // Pichi: errors and crashes go with the daily report, so they do not depend on detailed analytics.
    func recordError(area: AnalyticsErrorArea, code: AnalyticsErrorCode) {
        self.submit(to: .daily) { core, context in
            guard await core.recordError(area: area, code: code, context: context) else { return }
            await core.flushIfNeeded()
        }
    }

    func recordCrash(_ report: AnalyticsCrashReport, stored: @escaping @MainActor @Sendable () -> Void) {
        self.submit(to: .daily) { core, context in
            guard await core.recordCrash(report, context: context) else { return }
            await stored()
            await core.flushIfNeeded()
        }
    }

    func recordMeetingEvent(_ write: @escaping @Sendable (AnalyticsDatabase, Date) throws -> Void) {
        self.submit { core, context in
            await core.recordMeetingEvent(write, context: context)
        }
    }

    /// Counts accepted usage and attempted AI requests.
    func recordUsage(
        mode: AnalyticsUsageMode,
        transcriptionModel: AnalyticsModelDescriptor? = nil,
        aiModel: AnalyticsModelDescriptor? = nil
    ) {
        self.recordAppActivity()
        self.submit { core, context in
            await core.recordUsage(
                mode: mode,
                transcriptionModel: transcriptionModel,
                aiModel: aiModel,
                context: context
            )
        }
    }

    func recordModelUsage(
        role: AnalyticsModelRole,
        mode: AnalyticsUsageMode,
        descriptor: AnalyticsModelDescriptor
    ) {
        self.recordAppActivity()
        self.submit { core, context in
            await core.recordModelUsage(role: role, mode: mode, descriptor: descriptor, context: context)
        }
    }

    func recordReview(_ event: AnalyticsReviewEvent) {
        self.submit { core, context in
            await core.recordReview(event, context: context)
        }
    }

    /// Beta builds aggregate Fluid Intelligence throughput locally and emit one summary per day.
    func recordBetaDictationPerformance(
        fluidModel: AnalyticsFluidIntelligenceModel?,
        tokensPerSecond: Double?
    ) {
        self.submit { core, context in
            await core.recordBetaDictationPerformance(
                fluidModel: fluidModel,
                tokensPerSecond: tokensPerSecond,
                context: context
            )
        }
    }

    func recordInsertionLatency(
        path: AnalyticsInsertionPath,
        outcome: AnalyticsInsertionOutcome,
        requestMilliseconds: Int,
        readyMilliseconds: Int?,
        toggleStopMilliseconds: Int?
    ) {
        self.submit { core, context in
            await core.recordInsertionLatency(
                path: path,
                outcome: outcome,
                requestMilliseconds: requestMilliseconds,
                readyMilliseconds: readyMilliseconds,
                toggleStopMilliseconds: toggleStopMilliseconds,
                context: context
            )
        }
    }

    func recordOnboardingStarted(origin: AnalyticsOnboardingOrigin) {
        self.recordAppActivity()
        self.submit { core, context in
            await core.recordOnboardingStarted(origin: origin, context: context)
        }
    }

    func recordOnboardingStepViewed(_ step: AnalyticsOnboardingStep, origin: AnalyticsOnboardingOrigin) {
        self.submit { core, context in
            await core.recordOnboardingStepViewed(step, origin: origin, context: context)
        }
    }

    func recordOnboardingStepCompleted(
        _ step: AnalyticsOnboardingStep,
        outcome: AnalyticsOnboardingOutcome,
        origin: AnalyticsOnboardingOrigin,
        completesFlow: Bool = false
    ) {
        self.submit { core, context in
            await core.recordOnboardingStepCompleted(
                step,
                outcome: outcome,
                origin: origin,
                completesFlow: completesFlow,
                context: context
            )
        }
    }

    func recordOnboardingTryoutAttemptStarted(startMethod: AnalyticsOnboardingTryoutStartMethod) {
        let origin = SettingsStore.shared.analyticsOnboardingOrigin
        self.submit { core, context in
            await core.recordOnboardingTryoutAttemptStarted(
                startMethod: startMethod,
                origin: origin,
                context: context
            )
        }
    }

    func recordOnboardingTryoutAttemptResult(
        outcome: AnalyticsOnboardingTryoutOutcome,
        failureStage: AnalyticsOnboardingTryoutFailureStage? = nil
    ) {
        let origin = SettingsStore.shared.analyticsOnboardingOrigin
        self.submit { core, context in
            await core.recordOnboardingTryoutAttemptResult(
                outcome: outcome,
                failureStage: failureStage,
                origin: origin,
                context: context
            )
        }
    }

    func finishOnboardingTryout(
        outcome: AnalyticsOnboardingTryoutOutcome,
        failureStage: AnalyticsOnboardingTryoutFailureStage? = nil
    ) {
        let origin = SettingsStore.shared.analyticsOnboardingOrigin
        self.submit { core, context in
            await core.finishOnboardingTryout(
                outcome: outcome,
                failureStage: failureStage,
                origin: origin,
                context: context
            )
        }
    }

    func skipOnboardingTryout(origin: AnalyticsOnboardingOrigin) {
        self.submit { core, context in
            await core.skipOnboardingTryout(origin: origin, context: context)
        }
    }

    func recordModelDownloadStarted(
        id: UUID,
        descriptor: AnalyticsModelDescriptor,
        source: AnalyticsModelDownloadSource
    ) {
        self.recordAppActivity()
        self.submit { core, context in
            await core.recordModelDownloadStarted(
                id: id.uuidString.lowercased(),
                descriptor: descriptor,
                source: source,
                context: context
            )
        }
    }

    func recordModelDownloadFinished(
        id: UUID,
        descriptor: AnalyticsModelDescriptor,
        source: AnalyticsModelDownloadSource,
        outcome: AnalyticsModelDownloadOutcome,
        duration: TimeInterval?
    ) {
        self.submit { core, context in
            await core.recordModelDownloadFinished(
                id: id.uuidString.lowercased(),
                descriptor: descriptor,
                source: source,
                outcome: outcome,
                duration: duration,
                context: context
            )
        }
    }

    private func submit(
        to report: AnalyticsReport = .detailed,
        _ operation: @escaping @Sendable (AnalyticsCore, AnalyticsContext) async -> Void
    ) {
        guard let id = report.store.installID else { return }
        let context = Self.context(installID: id)
        self.enqueue(report) { core in
            await operation(core, context)
        }
    }

    private func enqueue(
        _ report: AnalyticsReport,
        operation: @escaping @Sendable (AnalyticsCore) async -> Void
    ) {
        guard !self.suspended else { return }
        let core = report == .daily ? self.daily : self.core
        let id = UUID()
        self.submissions[id] = Task(priority: .background) { [weak self] in
            defer { self?.submissions[id] = nil }
            guard !Task.isCancelled else { return }
            await operation(core)
        }
    }

    /// Cancels the uploads and joins every admitted local write before the profile's databases are released.
    /// The databases stay with their profile and are never copied to the next one.
    func suspendForProfileTransition() async {
        self.suspended = true
        let tasks = Array(self.submissions.values)
        for task in tasks { task.cancel() }
        await self.core.suspendForProfileTransition()
        await self.daily.suspendForProfileTransition()
        for task in tasks { await task.value }
    }

    /// Opens the reports of the selected profile, including a cleanup that it still owes.
    func activateCurrentProfile() {
        self.core = Self.makeCore(.detailed)
        self.daily = Self.makeCore(.daily)
        self.suspended = false
        self.bootstrap()
    }

    /// The daily report has its own connections, so nothing on the network ties it to the detailed one.
    private static let dailySession = AnalyticsUploadTransport.makeSession()

    private static func makeCore(_ report: AnalyticsReport) -> AnalyticsCore {
        AnalyticsCore(
            identity: report.store,
            storageURL: PrivateProfileStorage.current.directory("Analytics").appendingPathComponent(report.databaseName),
            session: report == .daily ? self.dailySession : AnalyticsUploadTransport.session
        )
    }

    private static var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
    }

    private static func context(installID: String) -> AnalyticsContext {
        let version = Self.appVersion
        return AnalyticsContext(
            config: AnalyticsConfig.fromBundle(),
            distinctID: installID,
            appVersion: version,
            collectsBetaPerformance: AnalyticsBuildPolicy
                .automaticallyCollectsDictationPerformance(appVersion: version)
        )
    }
}

nonisolated struct AnalyticsContext: Sendable {
    let config: AnalyticsConfig
    let distinctID: String
    let appVersion: String
    let collectsBetaPerformance: Bool
}

actor AnalyticsCore {
    private var context: AnalyticsContext?
    private let identity: AnalyticsIdentityStore
    private let storageURL: URL
    private let session: URLSession
    private let log: @Sendable (String) -> Void
    private var database: AnalyticsDatabase?
    private var flushTask: Task<Void, Never>?
    private var retiredFlushTasks: [Task<Void, Never>] = []
    private var activeUploadTask: Task<Int, Error>?
    private var isFlushing = false

    private let batchSize = 50

    init(
        identity: AnalyticsIdentityStore,
        storageURL: URL,
        session: URLSession = AnalyticsUploadTransport.session,
        log: @escaping @Sendable (String) -> Void = AnalyticsFailureLog.write
    ) {
        self.session = session
        self.identity = identity
        self.storageURL = storageURL
        self.log = log
    }

    func bootstrap(context: AnalyticsContext?) async {
        guard self.apply(context), let context else { return }
        do {
            let database = try self.database(for: context)
            if self.identity.report == .detailed {
                try database.finalizeDays(before: Date())
                try database.recoverInterruptedModelDownloads(at: Date())
                self.startFlushLoopIfNeeded()
            }
            await self.flushIfNeeded()
        } catch {
            self.logStore("bootstrap", error)
            self.stopFlushLoop()
        }
    }

    /// No second polling timer. Retry pending days on launch or the next activity.
    func recordActivity(context: AnalyticsContext) async {
        guard self.identity.report == .daily, self.apply(context) else { return }
        do {
            let database = try self.database(for: context)
            try database.recordActivity(at: Date())
            await self.flushIfNeeded()
        } catch {
            self.logStore("record", error)
        }
    }

    // MARK: Pichi events

    func recordError(area: AnalyticsErrorArea, code: AnalyticsErrorCode, context: AnalyticsContext) -> Bool {
        self.writeDaily(context: context) { database, date in
            try database.recordError(area: area, code: code, at: date)
        }
    }

    func recordCrash(_ report: AnalyticsCrashReport, context: AnalyticsContext) -> Bool {
        self.writeDaily(context: context) { database, date in
            try database.recordCrash(report, at: date)
        }
    }

    func recordMeetingEvent(_ write: (AnalyticsDatabase, Date) throws -> Void, context: AnalyticsContext) async {
        await self.write(context: context, operation: write)
    }

    private func writeDaily(
        context: AnalyticsContext,
        operation: (AnalyticsDatabase, Date) throws -> Void
    ) -> Bool {
        guard self.identity.report == .daily, self.apply(context) else { return false }
        do {
            try operation(self.database(for: context), Date())
            return true
        } catch {
            self.logStore("record", error)
            return false
        }
    }

    /// Cancels the upload and waits for every admitted task, so the profile's database is closed when this returns.
    func suspendForProfileTransition() async {
        self.stopFlushLoop()
        let retired = self.retiredFlushTasks
        self.retiredFlushTasks.removeAll()
        let uploadTask = self.activeUploadTask
        uploadTask?.cancel()
        if let uploadTask { _ = try? await uploadTask.value }
        for task in retired { await task.value }
        self.activeUploadTask = nil
        self.database = nil
        self.context = nil
    }

    private func logStore(_ operation: String, _ error: any Error) {
        if let line = AnalyticsFailureLog.store(.profile, operation: operation, error) { self.log(line) }
    }

    func recordUsage(
        mode: AnalyticsUsageMode,
        transcriptionModel: AnalyticsModelDescriptor?,
        aiModel: AnalyticsModelDescriptor?,
        context: AnalyticsContext
    ) async {
        await self.write(context: context) { database, date in
            try database.recordUsage(
                mode: mode,
                transcriptionModel: transcriptionModel,
                aiModel: aiModel,
                at: date
            )
        }
    }

    func recordModelUsage(
        role: AnalyticsModelRole,
        mode: AnalyticsUsageMode,
        descriptor: AnalyticsModelDescriptor,
        context: AnalyticsContext
    ) async {
        await self.write(context: context) { database, date in
            try database.recordModelUsage(role: role, mode: mode, descriptor: descriptor, at: date)
        }
    }

    func recordReview(_ event: AnalyticsReviewEvent, context: AnalyticsContext) async {
        await self.write(context: context) { database, date in
            try database.recordReview(event, at: date)
        }
    }

    func recordBetaDictationPerformance(
        fluidModel: AnalyticsFluidIntelligenceModel?,
        tokensPerSecond: Double?,
        context: AnalyticsContext
    ) async {
        guard context.collectsBetaPerformance else { return }
        await self.write(context: context) { database, date in
            try database.recordDictationPerformance(
                fluidModel: fluidModel,
                tokensPerSecond: tokensPerSecond,
                measuredAppVersion: context.appVersion,
                at: date
            )
        }
    }

    func recordInsertionLatency(
        path: AnalyticsInsertionPath,
        outcome: AnalyticsInsertionOutcome,
        requestMilliseconds: Int,
        readyMilliseconds: Int?,
        toggleStopMilliseconds: Int?,
        context: AnalyticsContext
    ) async {
        await self.write(context: context) { database, date in
            try database.recordInsertionLatency(
                path: path,
                outcome: outcome,
                requestMilliseconds: requestMilliseconds,
                readyMilliseconds: readyMilliseconds,
                toggleStopMilliseconds: toggleStopMilliseconds,
                at: date
            )
        }
    }

    func recordOnboardingStarted(origin: AnalyticsOnboardingOrigin, context: AnalyticsContext) async {
        await self.write(context: context) { database, date in
            try database.recordOnboardingStarted(origin: origin, at: date)
        }
    }

    func recordOnboardingStepViewed(
        _ step: AnalyticsOnboardingStep,
        origin: AnalyticsOnboardingOrigin,
        context: AnalyticsContext
    ) async {
        await self.write(context: context) { database, date in
            try database.recordOnboardingStepViewed(step, origin: origin, at: date)
        }
    }

    func recordOnboardingStepCompleted(
        _ step: AnalyticsOnboardingStep,
        outcome: AnalyticsOnboardingOutcome,
        origin: AnalyticsOnboardingOrigin,
        completesFlow: Bool,
        context: AnalyticsContext
    ) async {
        await self.write(context: context) { database, date in
            try database.recordOnboardingStepCompleted(
                step,
                outcome: outcome,
                origin: origin,
                completesFlow: completesFlow,
                at: date
            )
        }
    }

    func recordOnboardingTryoutAttemptStarted(
        startMethod: AnalyticsOnboardingTryoutStartMethod,
        origin: AnalyticsOnboardingOrigin,
        context: AnalyticsContext
    ) async {
        await self.write(context: context) { database, date in
            try database.recordOnboardingTryoutAttemptStarted(
                startMethod: startMethod,
                origin: origin,
                at: date
            )
        }
    }

    func recordOnboardingTryoutAttemptResult(
        outcome: AnalyticsOnboardingTryoutOutcome,
        failureStage: AnalyticsOnboardingTryoutFailureStage?,
        origin: AnalyticsOnboardingOrigin,
        context: AnalyticsContext
    ) async {
        await self.write(context: context) { database, date in
            try database.recordOnboardingTryoutAttemptResult(
                outcome: outcome,
                failureStage: failureStage,
                origin: origin,
                at: date
            )
        }
    }

    func finishOnboardingTryout(
        outcome: AnalyticsOnboardingTryoutOutcome,
        failureStage: AnalyticsOnboardingTryoutFailureStage?,
        origin: AnalyticsOnboardingOrigin,
        context: AnalyticsContext
    ) async {
        await self.write(context: context) { database, date in
            try database.finishOnboardingTryout(
                outcome: outcome,
                failureStage: failureStage,
                origin: origin,
                at: date
            )
        }
    }

    func skipOnboardingTryout(origin: AnalyticsOnboardingOrigin, context: AnalyticsContext) async {
        await self.write(context: context) { database, date in
            try database.skipOnboardingTryout(origin: origin, at: date)
        }
    }

    func recordModelDownloadStarted(
        id: String,
        descriptor: AnalyticsModelDescriptor,
        source: AnalyticsModelDownloadSource,
        context: AnalyticsContext
    ) async {
        await self.write(context: context) { database, date in
            try database.recordModelDownloadStarted(id: id, descriptor: descriptor, source: source, at: date)
        }
    }

    func recordModelDownloadFinished(
        id: String,
        descriptor: AnalyticsModelDescriptor,
        source: AnalyticsModelDownloadSource,
        outcome: AnalyticsModelDownloadOutcome,
        duration: TimeInterval?,
        context: AnalyticsContext
    ) async {
        await self.write(context: context) { database, date in
            try database.recordModelDownloadFinished(
                id: id,
                descriptor: descriptor,
                source: source,
                outcome: outcome,
                duration: duration,
                at: date
            )
        }
    }

    private func write(
        context: AnalyticsContext,
        operation: (AnalyticsDatabase, Date) throws -> Void
    ) async {
        guard self.identity.report == .detailed, self.apply(context) else { return }
        do {
            let database = try self.database(for: context)
            try operation(database, Date())
            self.startFlushLoopIfNeeded()
        } catch {
            self.logStore("record", error)
        }
    }

    /// All event types pass through here, including activity, beta reports and retries on launch.
    private func apply(_ context: AnalyticsContext?) -> Bool {
        let id = context?.distinctID
        guard self.identity.installID == id else { return false }
        if self.identity.needsPurge {
            self.activeUploadTask?.cancel()
            self.stopFlushLoop()
            self.context = nil
            do {
                try self.purgeStoredAnalyticsIfPresent()
                self.database = nil
                self.identity.didPurge(for: id)
            } catch {
                // Keep the durable purge request. No new work can run until cleanup succeeds.
                self.logStore("purge", error)
                return false
            }
        }
        guard let context, context.config.isConfigured, self.identity.installID == id else { return false }
        self.context = context
        return true
    }

    private func database(for context: AnalyticsContext) throws -> AnalyticsDatabase {
        if let database { return database }
        let database = try AnalyticsDatabase(
            url: self.storageURL,
            distinctID: context.distinctID,
            appVersion: context.appVersion
        )
        self.database = database
        return database
    }

    private func purgeStoredAnalyticsIfPresent() throws {
        if let database {
            try database.purgeAll()
            return
        }
        // fileExists also returns false when access fails. Only a missing file is safe to skip.
        do {
            _ = try FileManager.default.attributesOfItem(atPath: self.storageURL.path)
        } catch CocoaError.fileReadNoSuchFile {
            return
        }
        // Opening for cleanup must never create an installation ID.
        try AnalyticsDatabase(url: self.storageURL, distinctID: "", appVersion: "").purgeAll()
    }

    private func startFlushLoopIfNeeded() {
        guard self.flushTask == nil,
              let context,
              self.identity.installID == context.distinctID,
              context.config.isConfigured
        else { return }
        self.flushTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard !Task.isCancelled else { return }
                await self?.flushIfNeeded()
            }
        }
    }

    private func stopFlushLoop() {
        if let task = self.flushTask {
            task.cancel()
            self.retiredFlushTasks.append(task)
        }
        self.flushTask = nil
    }

    func flushIfNeeded() async {
        guard !self.isFlushing,
              let context,
              self.identity.installID == context.distinctID,
              context.config.isConfigured,
              let database
        else { return }

        self.isFlushing = true
        defer {
            self.activeUploadTask = nil
            self.isFlushing = false
        }

        let items: [AnalyticsOutboxItem]
        do {
            if self.identity.report == .detailed { try database.finalizeDays(before: Date()) }
            items = try database.readyOutbox(limit: self.batchSize, at: Date())
        } catch {
            self.logStore("flush", error)
            return
        }
        guard !items.isEmpty else { return }
        guard self.identity.installID == context.distinctID else { return }

        let ids = items.map(\.id)
        let uploadTask = Task {
            guard self.identity.installID == context.distinctID else {
                throw CancellationError()
            }
            return try await self.send(items: items, context: context)
        }
        self.activeUploadTask = uploadTask

        let result: Result<Int, any Error>
        do { result = .success(try await uploadTask.value) } catch { result = .failure(error) }
        guard self.identity.installID == context.distinctID else { return }
        if let line = AnalyticsFailureLog.upload(.profile, result) { self.log(line) }
        do {
            try database.completeUpload(ids: ids, status: try? result.get(), at: Date())
        } catch {
            self.logStore("complete_upload", error)
        }
    }

    private func send(items: [AnalyticsOutboxItem], context: AnalyticsContext) async throws -> Int {
        let identity = self.identity
        return try await AnalyticsUploadTransport.send(items: items, config: context.config, session: self.session) {
            identity.installID == context.distinctID
        }
    }
}
