import Foundation

/// Typed API for low-volume analytics.
final class AnalyticsService {
    static let shared = AnalyticsService()

    private let detailedConsentGate: DetailedAnalyticsConsentGate
    private let core: AnalyticsCore
    private lazy var installation = InstallationAnalytics(
        databaseURL: AppBrand.applicationSupportDirectory
            .appendingPathComponent("Analytics/installation-v1.sqlite3"),
        config: AnalyticsConfig.fromBundle(),
        appVersion: Self.appVersion
    )
    private var installationLaunchMode: Bool?
    private var installationSequence = 0
    private var suspended = false
    private var submissions: [UUID: Task<Void, Never>] = [:]

    private init() {
        let detailedConsentGate = DetailedAnalyticsConsentGate()
        self.detailedConsentGate = detailedConsentGate
        self.core = AnalyticsCore(detailedConsentGate: detailedConsentGate)
    }

    func bootstrap() {
        self.submit { core, context in
            await core.bootstrap(context: context)
        }
    }

    /// Launch can run before the saved account is restored.
    func recordInstallationLaunch() {
        guard self.installationLaunchMode == nil else { return }
        self.installationLaunchMode = PrivateProfileStorage.current.isGuest
        self.submitInstallationMode(confirmedGuestMode: nil)
    }

    func recordInstallationMode(isGuest: Bool) {
        self.submitInstallationMode(confirmedGuestMode: isGuest)
    }

    private func submitInstallationMode(confirmedGuestMode: Bool?) {
        guard let firstLaunchIsGuest = self.installationLaunchMode else { return }
        self.installationSequence += 1
        let sequence = self.installationSequence
        let installation = self.installation
        Task(priority: .background) {
            await installation.record(
                firstLaunchIsGuest: firstLaunchIsGuest, confirmedGuestMode: confirmedGuestMode, sequence: sequence
            )
        }
    }

    private static var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
    }

    func setDetailedAnalyticsEnabled(_ enabled: Bool, persist: () -> Void) {
        let profile = PrivateProfileStorage.current
        guard !self.suspended, profile.isReadable else { return }
        if enabled, !self.detailedConsentGate.canEnableDetails(for: profile) { return }
        let consentGeneration = self.detailedConsentGate.advance(revoking: enabled ? nil : profile)
        persist()
        let context = Self.context(
            detailedAnalyticsEnabled: enabled,
            detailedConsentGeneration: consentGeneration
        )
        self.enqueue(context: context) { core, context in
            await core.setDetailedAnalyticsEnabled(context: context)
        }
    }

    /// Records one active-user event per local day.
    func recordAppActivity() {
        self.submit { core, context in
            await core.recordActivity(.app, context: context)
        }
    }

    func recordError(area: AnalyticsErrorArea, code: AnalyticsErrorCode) {
        self.submit { core, context in
            await core.recordError(area: area, code: code, context: context)
        }
    }

    func recordMeetingPromptClosed(_ prompt: AnalyticsMeetingPrompt) {
        self.submit { core, context in
            await core.recordMeetingPromptClosed(prompt, context: context)
        }
    }

    func recordMeetingRecordingFinished(_ recording: AnalyticsMeetingRecording) {
        self.submit { core, context in
            await core.recordMeetingRecordingFinished(recording, context: context)
        }
    }

    func recordMeetingProcessingFinished(_ processing: AnalyticsMeetingProcessing) {
        self.submit { core, context in
            await core.recordMeetingProcessingFinished(processing, context: context)
        }
    }

    /// Counts accepted usage and attempted AI requests.
    func recordUsage(
        mode: AnalyticsUsageMode,
        transcriptionModel: AnalyticsModelDescriptor? = nil,
        aiModel: AnalyticsModelDescriptor? = nil
    ) {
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
        self.submit { core, context in
            await core.recordModelUsage(role: role, mode: mode, descriptor: descriptor, context: context)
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
        _ operation: @escaping @Sendable (AnalyticsCore, AnalyticsContext) async -> Void
    ) {
        let context = Self.context(
            detailedAnalyticsEnabled: SettingsStore.shared.shareDetailedAnalytics,
            detailedConsentGeneration: self.detailedConsentGate.currentGeneration
        )
        guard !self.suspended, context.profile.isReadable else { return }
        self.enqueue(context: context, operation: operation)
    }

    private func enqueue(context: AnalyticsContext,
                         operation: @escaping @Sendable (AnalyticsCore, AnalyticsContext) async -> Void) {
        let id = UUID()
        self.submissions[id] = Task(priority: .background) { [weak self, core] in
            defer { self?.submissions[id] = nil }
            guard !Task.isCancelled else { return }
            await operation(core, context)
        }
    }

    /// Cancel and join the transport and every admitted local write before releasing its DB.
    /// Legacy guest databases are retained in place and never copied to the next profile.
    func suspendForProfileTransition() async {
        self.suspended = true
        _ = self.detailedConsentGate.advance()
        let tasks = Array(self.submissions.values)
        for task in tasks { task.cancel() }
        await self.core.suspendForProfileTransition()
        for task in tasks { await task.value }
    }

    func activateCurrentProfile() { self.suspended = false }

    private static func context(
        detailedAnalyticsEnabled: Bool,
        detailedConsentGeneration: UInt64
    ) -> AnalyticsContext {
        let version = Self.appVersion
        return AnalyticsContext(
            profile: PrivateProfileStorage.current,
            detailedAnalyticsEnabled: detailedAnalyticsEnabled,
            detailedConsentGeneration: detailedConsentGeneration,
            config: AnalyticsConfig.fromBundle(),
            distinctID: AnalyticsIdentityStore.shared.anonymousInstallID,
            appVersion: version,
            collectsBetaPerformance: AnalyticsBuildPolicy
                .automaticallyCollectsDictationPerformance(appVersion: version)
        )
    }
}

private struct AnalyticsContext: Sendable {
    let profile: PrivateProfileSnapshot
    let detailedAnalyticsEnabled: Bool
    let detailedConsentGeneration: UInt64
    let config: AnalyticsConfig
    let distinctID: String
    let appVersion: String
    let collectsBetaPerformance: Bool
}

final nonisolated class DetailedAnalyticsConsentGate: @unchecked Sendable {
    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var unpersistedRevocations: [URL: Data] = [:]

    var currentGeneration: UInt64 {
        self.lock.withLock { self.generation }
    }

    func advance(revoking profile: PrivateProfileSnapshot? = nil) -> UInt64 {
        self.lock.withLock {
            self.generation &+= 1
            if let profile {
                let marker = Self.revocationURL(for: profile)
                let token = Data(UUID().uuidString.utf8)
                do {
                    try FileManager.default.createDirectory(at: marker.deletingLastPathComponent(),
                                                            withIntermediateDirectories: true)
                    try token.write(to: marker, options: .atomic)
                    self.unpersistedRevocations.removeValue(forKey: marker)
                } catch {
                    self.unpersistedRevocations[marker] = token
                }
            }
            return self.generation
        }
    }

    func accepts(_ generation: UInt64) -> Bool {
        self.lock.withLock { generation == self.generation }
    }

    func canEnableDetails(for profile: PrivateProfileSnapshot) -> Bool {
        self.lock.withLock { self.unpersistedRevocations[Self.revocationURL(for: profile)] == nil }
    }

    func pendingRevocation(for profile: PrivateProfileSnapshot) throws -> Data? {
        let marker = Self.revocationURL(for: profile)
        return try self.lock.withLock {
            try self.unpersistedRevocations[marker] ?? Self.readRevocation(at: marker)
        }
    }

    func completeRevocation(_ token: Data, for profile: PrivateProfileSnapshot) throws {
        let marker = Self.revocationURL(for: profile)
        try self.lock.withLock {
            let stored = try Self.readRevocation(at: marker)
            guard (self.unpersistedRevocations[marker] ?? stored) == token else { return }
            if stored != nil { try FileManager.default.removeItem(at: marker) }
            self.unpersistedRevocations.removeValue(forKey: marker)
        }
    }

    private static func revocationURL(for profile: PrivateProfileSnapshot) -> URL {
        profile.directory("Analytics").appendingPathComponent("pending-detailed-consent-revocation")
    }

    private static func readRevocation(at url: URL) throws -> Data? {
        do {
            return try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        }
    }
}

private actor AnalyticsCore {
    private var context: AnalyticsContext?
    private let detailedConsentGate: DetailedAnalyticsConsentGate
    private var database: AnalyticsDatabase?
    private var databaseProfile: PrivateProfileSnapshot?
    private var retiredFlushTasks: [Task<Void, Never>] = []
    private var flushTask: Task<Void, Never>?
    private var activeUploadTask: Task<Int, Error>?
    private var isFlushing = false
    private var detailedPurgeGeneration: UInt64?

    private let batchSize = 50
    private let log: @Sendable (String) -> Void

    init(detailedConsentGate: DetailedAnalyticsConsentGate, log: @escaping @Sendable (String) -> Void = AnalyticsFailureLog.write) {
        self.detailedConsentGate = detailedConsentGate
        self.log = log
    }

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
        self.databaseProfile = nil
        self.context = nil
        self.detailedPurgeGeneration = nil
    }

    private func accepts(_ context: AnalyticsContext) -> Bool {
        let current = PrivateProfileStorage.current
        return current.isReadable && current.id == context.profile.id
            && current.generation == context.profile.generation
            && self.detailedConsentGate.accepts(context.detailedConsentGeneration)
    }

    func bootstrap(context: AnalyticsContext) async {
        guard self.apply(context) else { return }
        do {
            try self.purgeStoredDetailedAnalyticsIfNeeded(context: context)
            guard context.config.isConfigured else { return }
            let database = try self.database(for: context)
            try database.finalizeDays(before: Date())
            if context.detailedAnalyticsEnabled {
                try database.recoverInterruptedModelDownloads(at: Date())
            }
            self.startFlushLoopIfNeeded()
            await self.flushIfNeeded()
        } catch {
            self.logStore("bootstrap", error)
            self.stopFlushLoop()
        }
    }

    func setDetailedAnalyticsEnabled(context: AnalyticsContext) async {
        guard self.apply(context) else { return }
        self.activeUploadTask?.cancel()
        self.stopFlushLoop()
        await self.bootstrap(context: context)
    }

    func recordActivity(_ kind: AnalyticsActivityKind, context: AnalyticsContext) async {
        await self.writeActivity(context: context) { database, date in
            try database.recordActivity(kind, at: date)
        }
    }

    func recordError(area: AnalyticsErrorArea, code: AnalyticsErrorCode, context: AnalyticsContext) async {
        await self.writeActivity(context: context) { database, date in
            try database.recordError(area: area, code: code, at: date)
        }
    }

    func recordMeetingPromptClosed(_ prompt: AnalyticsMeetingPrompt, context: AnalyticsContext) async {
        await self.writeDetailed(context: context) { database, date in
            try database.recordMeetingPromptClosed(prompt, at: date)
        }
    }

    func recordMeetingRecordingFinished(_ recording: AnalyticsMeetingRecording, context: AnalyticsContext) async {
        await self.writeDetailed(context: context) { database, date in
            try database.recordMeetingRecordingFinished(recording, at: date)
        }
    }

    func recordMeetingProcessingFinished(_ processing: AnalyticsMeetingProcessing, context: AnalyticsContext) async {
        await self.writeDetailed(context: context) { database, date in
            try database.recordMeetingProcessingFinished(processing, at: date)
        }
    }

    func recordUsage(
        mode: AnalyticsUsageMode,
        transcriptionModel: AnalyticsModelDescriptor?,
        aiModel: AnalyticsModelDescriptor?,
        context: AnalyticsContext
    ) async {
        await self.writeDetailed(context: context, fallbackActivity: .coreAction) { database, date in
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
        await self.writeDetailed(context: context, fallbackActivity: .coreAction) { database, date in
            try database.recordModelUsage(role: role, mode: mode, descriptor: descriptor, at: date)
        }
    }

    func recordBetaDictationPerformance(
        fluidModel: AnalyticsFluidIntelligenceModel?,
        tokensPerSecond: Double?,
        context: AnalyticsContext
    ) async {
        guard self.apply(context), context.collectsBetaPerformance,
              context.config.isConfigured
        else { return }
        do {
            let database = try self.database(for: context)
            try database.recordDictationPerformance(
                fluidModel: fluidModel,
                tokensPerSecond: tokensPerSecond,
                measuredAppVersion: context.appVersion,
                at: Date()
            )
            self.startFlushLoopIfNeeded()
        } catch {
            self.logStore("record", error)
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
        await self.writeDetailed(context: context) { database, date in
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
        await self.writeDetailed(context: context, fallbackActivity: .app) { database, date in
            try database.recordOnboardingStarted(origin: origin, at: date)
        }
    }

    func recordOnboardingStepViewed(
        _ step: AnalyticsOnboardingStep,
        origin: AnalyticsOnboardingOrigin,
        context: AnalyticsContext
    ) async {
        await self.writeDetailed(context: context) { database, date in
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
        await self.writeDetailed(context: context) { database, date in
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
        await self.writeDetailed(context: context) { database, date in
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
        await self.writeDetailed(context: context) { database, date in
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
        await self.writeDetailed(context: context) { database, date in
            try database.finishOnboardingTryout(
                outcome: outcome,
                failureStage: failureStage,
                origin: origin,
                at: date
            )
        }
    }

    func skipOnboardingTryout(origin: AnalyticsOnboardingOrigin, context: AnalyticsContext) async {
        await self.writeDetailed(context: context) { database, date in
            try database.skipOnboardingTryout(origin: origin, at: date)
        }
    }

    func recordModelDownloadStarted(
        id: String,
        descriptor: AnalyticsModelDescriptor,
        source: AnalyticsModelDownloadSource,
        context: AnalyticsContext
    ) async {
        await self.writeDetailed(context: context, fallbackActivity: .coreAction) { database, date in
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
        await self.writeDetailed(context: context) { database, date in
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

    private func writeActivity(
        context: AnalyticsContext,
        operation: (AnalyticsDatabase, Date) throws -> Void
    ) async {
        guard self.apply(context), context.config.isConfigured else { return }
        do {
            let database = try self.database(for: context)
            try operation(database, Date())
            self.startFlushLoopIfNeeded()
        } catch {
            self.logStore("record", error)
        }
    }

    private func writeDetailed(
        context: AnalyticsContext,
        fallbackActivity: AnalyticsActivityKind? = nil,
        operation: (AnalyticsDatabase, Date) throws -> Void
    ) async {
        guard self.apply(context), context.config.isConfigured else { return }
        let mayRecordDetails = context.detailedAnalyticsEnabled
        guard mayRecordDetails || fallbackActivity != nil else { return }
        do {
            let database = try self.database(for: context)
            let date = Date()
            if mayRecordDetails {
                try self.purgeStoredDetailedAnalyticsIfNeeded(context: context)
                try operation(database, date)
            } else if let fallbackActivity {
                try database.recordActivity(fallbackActivity, at: date)
            }
            self.startFlushLoopIfNeeded()
        } catch {
            self.logStore("record", error)
        }
    }

    private func apply(_ context: AnalyticsContext) -> Bool {
        guard self.accepts(context) else { return false }
        self.context = context
        return true
    }

    private func database(for context: AnalyticsContext) throws -> AnalyticsDatabase {
        guard self.accepts(context) else { throw CancellationError() }
        if let database {
            guard self.databaseProfile == context.profile else { throw CancellationError() }
            return database
        }
        let url = self.databaseURL(profile: context.profile)
        let database = try AnalyticsDatabase(
            url: url,
            distinctID: context.distinctID,
            appVersion: context.appVersion
        )
        self.database = database
        self.databaseProfile = context.profile
        return database
    }

    private func databaseURL(profile: PrivateProfileSnapshot) -> URL {
        profile.directory("Analytics").appendingPathComponent("analytics-v2.sqlite3")
    }

    private func purgeStoredDetailedAnalyticsIfNeeded(context: AnalyticsContext) throws {
        guard PrivateProfileStorage.isReadable(context.profile) else { throw CancellationError() }
        let revocation = try self.detailedConsentGate.pendingRevocation(for: context.profile)
        let disabledNeedsPurge = !context.detailedAnalyticsEnabled
            && self.detailedPurgeGeneration != context.detailedConsentGeneration
        // An opt-in that arrives before the opt-out task runs must still clear older details.
        guard disabledNeedsPurge || revocation != nil else { return }

        if let database {
            guard self.databaseProfile == context.profile else { throw CancellationError() }
            try database.purgeDetailedAnalytics()
        } else {
            let url = self.databaseURL(profile: context.profile)
            if FileManager.default.fileExists(atPath: url.path) {
                let existingDatabase = try AnalyticsDatabase(
                    url: url,
                    distinctID: context.distinctID,
                    appVersion: context.appVersion
                )
                try existingDatabase.purgeDetailedAnalytics()
            }
        }
        if let revocation {
            guard PrivateProfileStorage.isReadable(context.profile) else { throw CancellationError() }
            // Keep the marker if preferences could not confirm persistence. A later
            // purge can retry, and the marker still protects the queue on restart.
            if context.detailedAnalyticsEnabled || PrivateProfileDefaults.bound(to: context.profile).synchronize() {
                try self.detailedConsentGate.completeRevocation(revocation, for: context.profile)
            }
        }
        self.detailedPurgeGeneration = context.detailedConsentGeneration
    }

    private func startFlushLoopIfNeeded() {
        guard self.flushTask == nil,
              let context,
              self.accepts(context),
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

    private func flushIfNeeded() async {
        guard !self.isFlushing,
              let context,
              self.accepts(context),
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
            // A basic event may enter the core before the queued consent transition.
            try self.purgeStoredDetailedAnalyticsIfNeeded(context: context)
            try database.finalizeDays(before: Date())
            items = try database.readyOutbox(limit: self.batchSize, at: Date())
        } catch {
            self.logStore("flush", error)
            return
        }
        guard !items.isEmpty else { return }
        guard self.accepts(context) else { return }

        let ids = items.map(\.id)
        let uploadTask = Task {
            guard self.accepts(context) else {
                throw CancellationError()
            }
            return try await self.send(items: items, config: context.config)
        }
        self.activeUploadTask = uploadTask

        let result: Result<Int, any Error>
        do { result = .success(try await uploadTask.value) } catch { result = .failure(error) }
        guard self.accepts(context) else { return }
        if let line = AnalyticsFailureLog.upload(.profile, result) { self.log(line) }
        do {
            try database.completeUpload(ids: ids, status: try? result.get(), at: Date())
        } catch {
            self.logStore("complete_upload", error)
        }
    }

    private func logStore(_ operation: String, _ error: any Error) {
        if let line = AnalyticsFailureLog.store(.profile, operation: operation, error) { self.log(line) }
    }

    private func send(items: [AnalyticsOutboxItem], config: AnalyticsConfig) async throws -> Int {
        try await AnalyticsUploadTransport.send(items: items, config: config)
    }
}

// Uses the same durable outbox, batching and delivery as profile analytics,
// with a lifetime independent of account transitions and detailed consent.
actor InstallationAnalytics {
    private let databaseURL: URL
    private let config: AnalyticsConfig
    private let appVersion: String
    private let send: @Sendable ([AnalyticsOutboxItem], AnalyticsConfig) async throws -> Int
    private let log: @Sendable (String) -> Void
    private var database: AnalyticsDatabase?
    private var observation: (firstLaunchIsGuest: Bool, confirmedGuestMode: Bool?)?
    private var latestSequence = 0
    private var retryTask: Task<Void, Never>?
    private var isSending = false

    init(
        databaseURL: URL,
        config: AnalyticsConfig,
        appVersion: String,
        send: @escaping @Sendable ([AnalyticsOutboxItem], AnalyticsConfig) async throws -> Int = { items, config in
            try await AnalyticsUploadTransport.send(items: items, config: config)
        },
        log: @escaping @Sendable (String) -> Void = AnalyticsFailureLog.write
    ) {
        self.databaseURL = databaseURL
        self.config = config
        self.appVersion = appVersion
        self.log = log
        self.send = send
    }

    func record(firstLaunchIsGuest: Bool, confirmedGuestMode: Bool?, sequence: Int) async {
        guard self.config.isConfigured, sequence > self.latestSequence else { return }
        self.latestSequence = sequence
        self.observation = (firstLaunchIsGuest, confirmedGuestMode)
        self.startRetryLoop()
        await self.flushIfNeeded()
    }

    private func openDatabase() throws -> AnalyticsDatabase {
        if let database { return database }
        let database = try AnalyticsDatabase(url: self.databaseURL, distinctID: "", appVersion: self.appVersion)
        self.database = database
        return database
    }

    private func startRetryLoop() {
        guard self.retryTask == nil else { return }
        self.retryTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard !Task.isCancelled, let self else { return }
                await self.flushIfNeeded()
            }
        }
    }

    private func flushIfNeeded() async {
        do {
            let database = try self.openDatabase()
            if let observation = self.observation {
                try database.recordInstallation(
                    firstLaunchIsGuest: observation.firstLaunchIsGuest,
                    confirmedGuestMode: observation.confirmedGuestMode,
                    at: Date()
                )
                self.observation = nil
            }
            // Persist status changes even while an earlier batch is in flight.
            guard !self.isSending else { return }
            let items = try database.readyOutbox(limit: 50, at: Date())
            if !items.isEmpty {
                self.isSending = true
                defer { self.isSending = false }
                let result: Result<Int, any Error>
                do { result = .success(try await self.send(items, self.config)) } catch { result = .failure(error) }
                if let line = AnalyticsFailureLog.upload(.installation, result) { self.log(line) }
                try database.completeUpload(ids: items.map(\.id), status: try? result.get(), at: Date(), keepRejected: true)
            }
            if self.observation == nil, try !database.hasPendingOutboxItems() {
                self.retryTask?.cancel()
                self.retryTask = nil
                self.database = nil
            }
        } catch {
            // Keep the pending observation or durable batch for a later attempt.
            if let line = AnalyticsFailureLog.store(.installation, operation: "flush", error) { self.log(line) }
        }
    }
}
