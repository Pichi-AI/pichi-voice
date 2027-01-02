import Foundation

nonisolated enum AnalyticsReport: String, Identifiable {
    case daily
    case detailed

    var id: Self {
        self
    }

    var store: AnalyticsIdentityStore {
        self == .daily ? .daily : .shared
    }

    var databaseName: String {
        self == .daily ? "active-days.sqlite3" : "analytics-v2.sqlite3"
    }
}

/// Each report has its own choice, ID and pending cleanup, including across restarts.
final nonisolated class AnalyticsIdentityStore: @unchecked Sendable {
    // Pichi: every private profile has its own choices, IDs and pending cleanup.
    private static let detailedProfiles = PrivateProfileStoreCache<AnalyticsIdentityStore>()
    private static let dailyProfiles = PrivateProfileStoreCache<AnalyticsIdentityStore>()
    static var shared: AnalyticsIdentityStore { self.current(.detailed, in: self.detailedProfiles) }
    static var daily: AnalyticsIdentityStore { self.current(.daily, in: self.dailyProfiles) }

    let report: AnalyticsReport
    private let isReadable: @Sendable () -> Bool
    private let enabledKey: String
    private let idKey: String
    private let purgeKey: String

    private let defaults: UserDefaults
    private let lock = NSLock()
    private var currentID: String?
    private var pendingPurge: Bool
    private let purgeRequest: URL?

    private static let firstOpenKey = "AnalyticsFirstOpenAt"

    private static func current(
        _ report: AnalyticsReport,
        in profiles: PrivateProfileStoreCache<AnalyticsIdentityStore>
    ) -> AnalyticsIdentityStore {
        let profile = PrivateProfileStorage.current
        let create = { (profile: PrivateProfileSnapshot) in
            let defaults = PrivateProfileDefaults.bound(to: profile)
            let request = profile.isReadable ? self.purgeRequest(for: report, of: profile) : nil
            return AnalyticsIdentityStore(defaults: defaults, report: report, purgeRequest: request) {
                PrivateProfileStorage.isReadable(profile)
            }
        }
        // A concealed profile reads as switched off. Keep that answer out of the cache: the profile may return.
        return profile.isReadable ? profiles.value(for: profile, create: create) : create(profile)
    }

    /// Pichi: a file beside the reports asks to delete them unsent, and it stays until they are gone. Settings reach the
    /// disk later than files, so after a power cut the file can be all that is left of an opt-out. Versions up to 0.7 left
    /// the same file for the detailed report.
    private static func purgeRequest(for report: AnalyticsReport, of profile: PrivateProfileSnapshot) -> URL {
        profile.directory("Analytics").appendingPathComponent("pending-\(report.rawValue)-consent-revocation")
    }

    private static func isRequested(_ request: URL) -> Bool {
        do {
            _ = try FileManager.default.attributesOfItem(atPath: request.path)
            return true
        } catch CocoaError.fileReadNoSuchFile {
            return false
        } catch {
            // A file that cannot be read may still be a request.
            return true
        }
    }

    init(
        defaults: UserDefaults = .standard,
        report: AnalyticsReport = .detailed,
        purgeRequest: URL? = nil,
        isReadable: @escaping @Sendable () -> Bool = { true }
    ) {
        self.defaults = defaults
        self.report = report
        self.purgeRequest = purgeRequest
        self.isReadable = isReadable
        let legacyKey = "ShareAnonymousAnalytics"
        self.enabledKey = report == .daily ? "ShareDailyUsage" : legacyKey
        self.idKey = report == .daily ? "DailyUsageInstallID" : "AnalyticsAnonymousInstallID"
        self.purgeKey = report == .daily ? "DailyUsagePurgePending" : "AnalyticsPurgePending"
        // Snapshot the old choice once, before either switch can change independently.
        if report == .daily, defaults.object(forKey: self.enabledKey) == nil {
            defaults.set(defaults.object(forKey: legacyKey) == nil || defaults.bool(forKey: legacyKey), forKey: self.enabledKey)
        }
        // Read the choice before asking for access, so a profile concealed meanwhile never counts as switched on.
        let enabled = (defaults.object(forKey: self.enabledKey) == nil || defaults.bool(forKey: self.enabledKey)) && isReadable()
        self.pendingPurge = !enabled || defaults.bool(forKey: self.purgeKey) || purgeRequest.map(Self.isRequested) == true
        if enabled {
            if let existing = defaults.string(forKey: self.idKey), !existing.isEmpty {
                self.currentID = existing
            } else {
                self.currentID = self.newInstallID()
            }
        } else {
            defaults.removeObject(forKey: self.idKey)
        }
    }

    private func newInstallID() -> String {
        let id = UUID().uuidString
        self.defaults.set(id, forKey: self.idKey)
        return id
    }

    /// A fresh ID on re-enable also invalidates detached work from the previous session.
    var installID: String? {
        guard self.isReadable() else { return nil }
        return self.lock.withLock { self.currentID }
    }

    var needsPurge: Bool {
        guard self.isReadable() else { return false }
        return self.lock.withLock { self.pendingPurge }
    }

    func setEnabled(_ enabled: Bool) {
        guard self.isReadable() else { return }
        self.lock.withLock {
            guard enabled != (self.currentID != nil) else { return }
            // Persist cleanup before a rapid off/on or quit can leave old reports behind.
            if !enabled || self.pendingPurge {
                self.pendingPurge = true
                self.savePurgeRequest()
                self.defaults.set(true, forKey: self.purgeKey)
            }
            self.defaults.set(enabled, forKey: self.enabledKey)
            if enabled {
                self.currentID = self.newInstallID()
            } else {
                self.currentID = nil
                self.defaults.removeObject(forKey: self.idKey)
                _ = self.defaults.synchronize()
            }
        }
    }

    private func savePurgeRequest() {
        guard let request = self.purgeRequest else { return }
        // Without the file the saved choice still asks for the cleanup.
        try? FileManager.default.createDirectory(at: request.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data("request".utf8).write(to: request, options: .atomic)
    }

    func didPurge(for id: String?) {
        let isCurrent = self.lock.withLock {
            guard self.currentID == id else { return false }
            self.pendingPurge = false
            return true
        }
        guard isCurrent else { return }
        // Saving makes SwiftUI wait for the main thread, which may itself be waiting for the lock.
        if Thread.isMainThread {
            self.clearSavedPurge()
        } else {
            DispatchQueue.main.async { self.clearSavedPurge() }
        }
    }

    private func clearSavedPurge() {
        guard self.isReadable(), !self.needsPurge else { return }
        if let request = self.purgeRequest { try? FileManager.default.removeItem(at: request) }
        self.defaults.removeObject(forKey: self.purgeKey)
    }

    /// Returns whether this is the first recorded launch.
    @discardableResult
    func ensureFirstOpenRecorded() -> Bool {
        guard self.isReadable() else { return false }
        if self.defaults.object(forKey: Self.firstOpenKey) == nil {
            self.defaults.set(Date().timeIntervalSince1970, forKey: Self.firstOpenKey)
            return true
        }
        return false
    }

    var firstOpenAt: Date? {
        let timestamp = self.defaults.double(forKey: Self.firstOpenKey)
        return timestamp > 0 ? Date(timeIntervalSince1970: timestamp) : nil
    }
}
