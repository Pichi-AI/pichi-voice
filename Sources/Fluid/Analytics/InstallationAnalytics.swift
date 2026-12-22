import Foundation

extension AnalyticsService {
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
