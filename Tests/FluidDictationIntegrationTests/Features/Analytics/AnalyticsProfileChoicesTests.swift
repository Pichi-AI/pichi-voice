@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Pichi: every private profile has its own two analytics choices and random IDs, a concealed profile
/// never reports, and a restored backup can only switch a report off.
@MainActor
final class AnalyticsProfileChoicesTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("AnalyticsProfileChoices-\(UUID().uuidString)", isDirectory: true)
    private var original: PrivateProfileSnapshot?
    private var domains: Set<String> = []

    override func setUp() async throws {
        self.original = PrivateProfileStorage.current
    }

    override func tearDown() async throws {
        if let original { PrivateProfileStorage.select(original) }
        for domain in self.domains { UserDefaults.standard.removePersistentDomain(forName: domain) }
        try? FileManager.default.removeItem(at: self.root)
    }

    /// The same name is the same account, opened again with a new generation as after a restart.
    private func select(_ name: String) throws {
        let identity = AccountIdentity(issuer: "https://synthetic.invalid/analytics", subject: name + self.root.lastPathComponent, internalUserID: name)
        let context = AccountContext(identity: identity, organizationID: "organization", workspaceID: "workspace", generation: UUID())
        let profile = try PrivateProfileStorage.proposed(context: context, generation: UUID(), legacyRootDirectory: self.root)
        self.domains.insert(AppBrand.storageNamespace + ".private-profile." + profile.id)
        PrivateProfileStorage.select(profile)
    }

    func testEachProfileKeepsItsOwnChoicesAndRandomIDs() throws {
        try self.select("first")
        let daily = try XCTUnwrap(AnalyticsIdentityStore.daily.installID, "A new profile shares both reports")
        let detailed = try XCTUnwrap(AnalyticsIdentityStore.shared.installID)
        XCTAssertNotEqual(daily, detailed, "Nothing links the two reports")
        AnalyticsIdentityStore.shared.setEnabled(false)

        try self.select("second")
        XCTAssertNotNil(AnalyticsIdentityStore.shared.installID, "Another profile's opt-out stays with it")
        XCTAssertNotEqual(AnalyticsIdentityStore.daily.installID, daily)

        try self.select("first")
        XCTAssertEqual(AnalyticsIdentityStore.daily.installID, daily)
        XCTAssertNil(AnalyticsIdentityStore.shared.installID)
        XCTAssertTrue(AnalyticsIdentityStore.shared.needsPurge, "Its cleanup is still owed after a restart")
    }

    func testConcealedProfileReadsAsOffAndKeepsItsChoice() throws {
        try self.select("concealed")
        let held = AnalyticsIdentityStore.daily
        let id = try XCTUnwrap(held.installID)

        PrivateProfileStorage.conceal(generation: UUID())
        for store in [held, AnalyticsIdentityStore.daily, AnalyticsIdentityStore.shared] {
            XCTAssertNil(store.installID)
            XCTAssertFalse(store.needsPurge, "Hiding a profile is not an opt-out, so nothing is deleted")
            store.setEnabled(false)
            store.setEnabled(true)
            XCTAssertFalse(store.ensureFirstOpenRecorded())
        }

        try self.select("concealed")
        XCTAssertEqual(AnalyticsIdentityStore.daily.installID, id)
        XCTAssertFalse(AnalyticsIdentityStore.daily.needsPurge)
        XCTAssertNotNil(AnalyticsIdentityStore.shared.installID)
    }

    /// Up to 0.7 an opt-out that was taken back before its cleanup ran left only a file that asked for the cleanup.
    func testAnUnfinishedOptOutOfAnEarlierVersionStillDeletesItsReports() async throws {
        try self.select("updated")
        let folder = PrivateProfileStorage.current.directory("Analytics")
        let reports = folder.appendingPathComponent(AnalyticsReport.detailed.databaseName)
        let request = folder.appendingPathComponent("pending-detailed-consent-revocation")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let earlier = try AnalyticsDatabase(url: reports, distinctID: "earlier-version", appVersion: "0.7.1")
        try earlier.recordOnboardingStarted(origin: .firstRun, at: Date())
        XCTAssertFalse(try earlier.readyOutbox(limit: 10, at: .distantFuture).isEmpty)
        try Data("request".utf8).write(to: request)

        let store = AnalyticsIdentityStore.shared
        let id = try XCTUnwrap(store.installID, "The report is switched on again")
        XCTAssertTrue(store.needsPurge)
        XCTAssertFalse(AnalyticsIdentityStore.daily.needsPurge, "The request was about details only")
        XCTAssertTrue(FileManager.default.fileExists(atPath: request.path), "The request stays until the reports are gone")

        // The Mac loses power here, before any setting reached the disk: the file alone still asks for the cleanup.
        XCTAssertNil(PrivateProfileDefaults.bound(to: PrivateProfileStorage.current).object(forKey: "AnalyticsPurgePending"))
        try self.select("updated")
        let reopened = AnalyticsIdentityStore.shared
        XCTAssertTrue(reopened.needsPurge)
        let core = AnalyticsCore(identity: reopened, storageURL: reports, log: { _ in })
        await core.bootstrap(context: AnalyticsContext(
            config: AnalyticsConfig(postHogApiKey: "phc_test_fixture", postHogHost: "https://analytics.invalid"),
            distinctID: id,
            appVersion: "0.8.0",
            collectsBetaPerformance: false
        ))
        XCTAssertTrue(try earlier.readyOutbox(limit: 10, at: .distantFuture).isEmpty, "Nothing from before the opt-out is sent")
        XCTAssertFalse(reopened.needsPurge)
        XCTAssertFalse(FileManager.default.fileExists(atPath: request.path))
        try self.select("updated")
        XCTAssertFalse(AnalyticsIdentityStore.shared.needsPurge, "The cleanup is not repeated")
    }

    /// Settings reach the disk later than files, so an opt-out must survive without them.
    func testAnOptOutOutlivesTheLossOfUnsavedSettings() throws {
        for report in [AnalyticsReport.daily, .detailed] {
            try self.select("power-cut-\(report.rawValue)")
            XCTAssertNotNil(report.store.installID)
            XCTAssertFalse(report.store.needsPurge)
            let other: AnalyticsReport = report == .daily ? .detailed : .daily
            report.store.setEnabled(false)

            // The Mac loses power before the settings are written: they are as they were, only the file is new.
            let defaults = PrivateProfileDefaults.bound(to: PrivateProfileStorage.current)
            for key in ["ShareDailyUsage", "ShareAnonymousAnalytics", "DailyUsagePurgePending", "AnalyticsPurgePending"] {
                defaults.removeObject(forKey: key)
            }
            try self.select("power-cut-\(report.rawValue)")
            XCTAssertTrue(report.store.needsPurge, "\(report): what was collected before is still deleted unsent")
            XCTAssertFalse(other.store.needsPurge, "\(report): the other report was never switched off")

            report.store.didPurge(for: report.store.installID)
            try self.select("power-cut-\(report.rawValue)")
            XCTAssertFalse(report.store.needsPurge, "\(report): the cleanup is not repeated")
        }
    }

    func testRestoredBackupOnlySwitchesReportsOff() throws {
        try self.select("restored")
        let suite = "AnalyticsProfileChoices-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults, initializeDesktop: false)
        let both = settings.makeBackupPayload()
        XCTAssertEqual(both.shareDailyUsage, true)
        XCTAssertTrue(both.shareAnonymousAnalytics)

        settings.setSharing(false, for: .detailed)
        let onlyDaily = settings.makeBackupPayload()
        XCTAssertEqual(onlyDaily.shareDailyUsage, true)
        XCTAssertFalse(onlyDaily.shareAnonymousAnalytics)
        settings.restore(from: both)
        XCTAssertTrue(settings.shares(.daily))
        XCTAssertFalse(settings.shares(.detailed), "A backup never reverses an opt-out")

        settings.setSharing(true, for: .detailed)
        settings.restore(from: onlyDaily)
        XCTAssertTrue(settings.shares(.daily))
        XCTAssertFalse(settings.shares(.detailed))

        // A backup from before the two switches had one choice for everything it sent.
        var old = onlyDaily
        old.shareDailyUsage = nil
        settings.restore(from: old)
        XCTAssertFalse(settings.shares(.daily))
    }
}
