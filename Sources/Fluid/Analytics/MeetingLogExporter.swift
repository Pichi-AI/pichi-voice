import Foundation

nonisolated struct MeetingLogEntry: Sendable {
    let date: Date
    let level: String
    let message: String
    let profile: PrivateProfileSnapshot
}

/// Durable queue and delivery of approved meeting log lines. It only observes messages already
/// written to the local log, so a full disk or a dead network never reaches the recording.
actor MeetingLogExporter {
    typealias Send = @Sendable ([AnalyticsOutboxItem], _ profileID: String, AnalyticsLogConfig) async throws -> Int

    static let interval: TimeInterval = 5 * 60
    static let maximumDelay: TimeInterval = 60 * 60
    /// Loki refuses lines older than a week by default.
    static let maximumAge: TimeInterval = 6 * 24 * 60 * 60

    let config: AnalyticsLogConfig
    private let appVersion: String
    private let appBuild: String
    private let queueLimit: Int
    private let batchSize: Int
    private let profileID: @Sendable () -> String
    private let detailedEnabled: @MainActor @Sendable () -> Bool
    private let send: Send
    private let log: @Sendable (String) -> Void
    private let now: @Sendable () -> Date

    private var database: AnalyticsDatabase?
    private var databaseProfile: PrivateProfileSnapshot?
    private var activeUpload: Task<Int, any Error>?
    private var loop: Task<Void, Never>?
    private var isFlushing = false
    private var isSuspended = false
    private var failedAttempts = 0
    private var nextAttemptAt = Date.distantPast
    private var storeFailureLogged = false

    init(
        config: AnalyticsLogConfig,
        appVersion: String,
        appBuild: String,
        queueLimit: Int = 5000,
        batchSize: Int = 200,
        profileID: @escaping @Sendable () -> String = { AnalyticsIdentityStore.shared.anonymousInstallID },
        detailedEnabled: @escaping @MainActor @Sendable () -> Bool,
        send: @escaping Send = { try await MeetingLogTransport.send(items: $0, profileID: $1, config: $2) },
        log: @escaping @Sendable (String) -> Void = AnalyticsFailureLog.write,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.config = config
        self.appVersion = appVersion
        self.appBuild = appBuild
        self.queueLimit = queueLimit
        self.batchSize = batchSize
        self.profileID = profileID
        self.detailedEnabled = detailedEnabled
        self.send = send
        self.log = log
        self.now = now
    }

    func start() {
        guard self.config.isConfigured, self.loop == nil else { return }
        self.loop = Task { [weak self] in
            while !Task.isCancelled {
                guard await self?.flush() != nil else { return }
                try? await Task.sleep(for: .seconds(Self.interval))
            }
        }
    }

    func record(_ entry: MeetingLogEntry) async {
        guard self.config.isConfigured, let line = MeetingLogLine(entry.message) else { return }
        let detailed = await self.detailedEnabled()
        guard line.isFailure || detailed, self.accepts(entry.profile) else { return }
        do {
            let text = "level=\(entry.level.lowercased()) \(line.text) app_version=\(self.appVersion) build=\(self.appBuild)"
            try self.openDatabase(for: entry.profile).recordMeetingLog(
                MeetingLogTransport.payload(text, at: entry.date),
                isFailure: line.isFailure,
                at: entry.date,
                limit: self.queueLimit
            )
            self.storeFailureLogged = false
        } catch {
            self.logStoreFailure("record", error)
        }
    }

    /// Sends oldest lines first. Loki refuses a line that is far behind the newest one in its
    /// stream, so a failed batch holds back the whole queue rather than only its own rows.
    func flush() async {
        guard self.config.isConfigured, !self.isFlushing, self.now() >= self.nextAttemptAt else { return }
        self.isFlushing = true
        defer { self.isFlushing = false }
        while await self.sendNextBatch() {}
    }

    /// Takes the choice that was made, because the setting may already have changed again.
    func detailedAnalyticsChanged(to enabled: Bool) {
        guard self.config.isConfigured, !enabled else { return }
        self.activeUpload?.cancel()
        let profile = PrivateProfileStorage.current
        guard self.accepts(profile) else { return }
        do {
            try self.openDatabase(for: profile).purgeMeetingLogDetails()
        } catch {
            self.logStoreFailure("purge", error)
        }
    }

    func suspendForProfileTransition() async {
        self.isSuspended = true
        self.activeUpload?.cancel()
        _ = await self.activeUpload?.result
        self.database = nil
        self.databaseProfile = nil
    }

    func activateCurrentProfile() {
        self.isSuspended = false
        self.failedAttempts = 0
        self.nextAttemptAt = .distantPast
    }

    private func sendNextBatch() async -> Bool {
        let detailed = await self.detailedEnabled()
        let profile = PrivateProfileStorage.current
        let profileID = self.profileID()
        guard self.accepts(profile), !profileID.isEmpty else { return false }
        do {
            let database = try self.openDatabase(for: profile)
            try database.discardMeetingLogs(before: self.now().addingTimeInterval(-Self.maximumAge))
            if !detailed { try database.purgeMeetingLogDetails() }
            let items = try database.readyOutbox(limit: self.batchSize, at: self.now())
            guard !items.isEmpty else { return false }

            let upload = Task { [send = self.send, config = self.config] in try await send(items, profileID, config) }
            self.activeUpload = upload
            let result = await upload.result
            self.activeUpload = nil
            guard self.accepts(profile) else { return false }
            return try self.finish(items.map(\.id), in: database, result, cancelled: upload.isCancelled)
        } catch {
            self.logStoreFailure("flush", error)
            return false
        }
    }

    private func finish(
        _ ids: [String], in database: AnalyticsDatabase, _ result: Result<Int, any Error>, cancelled: Bool
    ) throws -> Bool {
        let status = try? result.get()
        if status == nil, cancelled { return false }
        if let line = AnalyticsFailureLog.upload(.meetingLogs, result) { self.log(line) }
        switch status {
        case .some(200..<300):
            try database.acknowledgeUploaded(ids: ids, at: self.now())
        case .some(400), .some(413), .some(422):
            try database.discardPermanently(ids: ids)
        default:
            self.failedAttempts += 1
            let delay = Self.interval * pow(2, Double(min(self.failedAttempts, 10) - 1))
            self.nextAttemptAt = self.now().addingTimeInterval(min(delay, Self.maximumDelay))
            return false
        }
        self.failedAttempts = 0
        return true
    }

    private func accepts(_ profile: PrivateProfileSnapshot) -> Bool {
        !self.isSuspended && PrivateProfileStorage.isReadable(profile)
    }

    private func openDatabase(for profile: PrivateProfileSnapshot) throws -> AnalyticsDatabase {
        if let database, self.databaseProfile == profile { return database }
        let database = try AnalyticsDatabase(
            url: profile.directory("Analytics").appendingPathComponent("meeting-logs-v1.sqlite3"),
            distinctID: "",
            appVersion: self.appVersion
        )
        self.database = database
        self.databaseProfile = profile
        return database
    }

    private func logStoreFailure(_ operation: String, _ error: any Error) {
        guard !self.storeFailureLogged, let line = AnalyticsFailureLog.store(.meetingLogs, operation: operation, error) else { return }
        self.storeFailureLogged = true
        self.log(line)
    }
}

/// Loki push API. Each profile is its own stream, because lines delayed by a missing network
/// would be refused as too old next to newer lines from other people.
nonisolated enum MeetingLogTransport {
    static func payload(_ text: String, at date: Date) throws -> Data {
        let nanoseconds = Int64(date.timeIntervalSince1970 * 1_000_000) * 1000
        return try JSONSerialization.data(withJSONObject: [String(nanoseconds), text])
    }

    static func request(items: [AnalyticsOutboxItem], profileID: String, config: AnalyticsLogConfig) throws -> URLRequest {
        guard let url = config.pushURL else { throw URLError(.badURL) }
        let values = items.compactMap { try? JSONSerialization.jsonObject(with: $0.payload) as? [String] }
        let stream = [
            "app": "pichi-voice",
            "app_bundle_id": Bundle.main.bundleIdentifier ?? "unknown",
            "profile": profileID,
        ]
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(config.authorization, forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["streams": [["stream": stream, "values": values] as [String: Any]]])
        return request
    }

    static func send(items: [AnalyticsOutboxItem], profileID: String, config: AnalyticsLogConfig) async throws -> Int {
        let request = try self.request(items: items, profileID: profileID, config: config)
        let (_, response) = try await AnalyticsUploadTransport.session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return http.statusCode
    }
}

/// Connects the local logger to the exporter. Lines wait in a bounded buffer, so a burst drops
/// extra copies instead of growing memory; the local log keeps every line.
final class MeetingLogExport {
    static let shared = MeetingLogExport(exporter: MeetingLogExporter(
        config: AnalyticsLogConfig.fromBundle(),
        appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown",
        appBuild: Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "unknown",
        detailedEnabled: { SettingsStore.shared.shareDetailedAnalytics }
    ))

    private let exporter: MeetingLogExporter
    private var continuation: AsyncStream<MeetingLogEntry>.Continuation?
    private var consumer: Task<Void, Never>?

    init(exporter: MeetingLogExporter) {
        self.exporter = exporter
    }

    func start() {
        guard self.exporter.config.isConfigured, self.consumer == nil else { return }
        let (entries, continuation) = AsyncStream.makeStream(of: MeetingLogEntry.self, bufferingPolicy: .bufferingOldest(1000))
        let exporter = self.exporter
        self.continuation = continuation
        self.consumer = Task.detached(priority: .utility) {
            for await entry in entries { await exporter.record(entry) }
        }
        DebugLogger.shared.setObserver { level, message, profile in
            continuation.yield(MeetingLogEntry(date: Date(), level: level.rawValue, message: message, profile: profile))
        }
        AnalyticsService.shared.detailedAnalyticsChanged = { enabled in
            Task { await exporter.detailedAnalyticsChanged(to: enabled) }
        }
        Task(priority: .utility) { await exporter.start() }
    }

    /// Returns after every line logged before the call has been offered to the queue.
    func stop() async {
        DebugLogger.shared.setObserver(nil)
        AnalyticsService.shared.detailedAnalyticsChanged = nil
        await DebugLogger.shared.joinForProfileTransition()
        self.continuation?.finish()
        await self.consumer?.value
        self.continuation = nil
        self.consumer = nil
    }

    func suspendForProfileTransition() async { await self.exporter.suspendForProfileTransition() }
    func activateCurrentProfile() async { await self.exporter.activateCurrentProfile() }
}
