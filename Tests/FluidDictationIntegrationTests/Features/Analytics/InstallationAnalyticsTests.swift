@testable import FluidVoice_Debug
import Foundation
import SQLite3
import XCTest

final class InstallationAnalyticsTests: XCTestCase {
    private let config = AnalyticsConfig(
        postHogApiKey: "phc_installation_fixture",
        postHogHost: "https://synthetic.invalid"
    )

    func testGuestLaunchAndSignInUseOneInstallAcrossRestartsAndUpdates() async throws {
        let root = try self.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("installation.sqlite3")
        let transport = CapturedInstallationBatches()
        let firstProcess = self.installation(url, version: "0.4.2", transport: transport)

        await firstProcess.record(firstLaunchIsGuest: true, confirmedGuestMode: nil, sequence: 1)
        await firstProcess.record(firstLaunchIsGuest: true, confirmedGuestMode: true, sequence: 2)
        await firstProcess.record(firstLaunchIsGuest: true, confirmedGuestMode: false, sequence: 3)
        await firstProcess.record(firstLaunchIsGuest: true, confirmedGuestMode: false, sequence: 4)

        // The app boots in guest mode before restoring an account. Bootstrap
        // alone must not write a spurious guest transition on every restart.
        let secondProcess = self.installation(url, version: "0.4.3", transport: transport)
        await secondProcess.record(firstLaunchIsGuest: true, confirmedGuestMode: nil, sequence: 1)
        await secondProcess.record(firstLaunchIsGuest: true, confirmedGuestMode: false, sequence: 2)
        let initial = try await self.events(from: transport)
        XCTAssertEqual(initial.map(\.name), [.installationFirstLaunch, .installationGuestStatusChanged])
        XCTAssertEqual(initial.map(\.isGuest), [true, false])
        let id = try XCTUnwrap(initial.first?.distinctID)
        XCTAssertNotNil(UUID(uuidString: id))
        XCTAssertEqual(initial.map(\.distinctID), [id, id])
        XCTAssertTrue(initial.allSatisfy { $0.appVersion == "0.4.2" })

        await secondProcess.record(firstLaunchIsGuest: true, confirmedGuestMode: true, sequence: 3)
        let afterSignOut = try await self.events(from: transport)
        XCTAssertEqual(afterSignOut.count, 3)
        XCTAssertEqual(afterSignOut.last?.name, .installationGuestStatusChanged)
        XCTAssertEqual(afterSignOut.last?.isGuest, true)
        XCTAssertEqual(afterSignOut.last?.appVersion, "0.4.3")
        XCTAssertEqual(afterSignOut.last?.distinctID, id)
    }

    func testFirstLaunchAfterUpgradeIsRecordedDespitePreviousActivity() async throws {
        let root = try self.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let profileURL = root.appendingPathComponent("analytics-v2.sqlite3")
        let profile = try AnalyticsDatabase(url: profileURL, distinctID: "legacy-profile", appVersion: "0.4.1")
        let oldDate = Date().addingTimeInterval(-14 * 86_400)
        try profile.recordActivity(.app, at: oldDate)
        // The finished day becomes its daily summary row.
        try profile.finalizeDays(before: Date())
        let previousRows = try profile.readyOutbox(limit: 10, at: Date())
        XCTAssertEqual(previousRows.count, 1)

        let transport = CapturedInstallationBatches()
        let service = self.installation(root.appendingPathComponent("installation.sqlite3"),
                                        version: "0.4.2", transport: transport)
        await service.record(firstLaunchIsGuest: true, confirmedGuestMode: nil, sequence: 1)

        let received = try await self.events(from: transport)
        let request = try XCTUnwrap(received.first)
        XCTAssertEqual(request.name, .installationFirstLaunch)
        XCTAssertEqual(request.isGuest, true)
        XCTAssertEqual(request.appVersion, "0.4.2")
        XCTAssertNotEqual(request.distinctID, "legacy-profile")
        XCTAssertEqual(try profile.readyOutbox(limit: 10, at: Date()).first?.id, previousRows.first?.id)
    }

    func testEarlyAccountRestorePreservesFirstLaunchAndIgnoresStaleBootstrap() async throws {
        let root = try self.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = CapturedInstallationBatches()
        let service = self.installation(root.appendingPathComponent("installation.sqlite3"),
                                        version: "0.4.2", transport: transport)

        await service.record(firstLaunchIsGuest: true, confirmedGuestMode: false, sequence: 2)
        await service.record(firstLaunchIsGuest: true, confirmedGuestMode: nil, sequence: 1)
        let events = try await self.events(from: transport)
        XCTAssertEqual(events.map(\.name), [.installationFirstLaunch, .installationGuestStatusChanged])
        XCTAssertEqual(events.map(\.isGuest), [true, false])
        XCTAssertEqual(Set(events.map(\.distinctID)).count, 1)
    }

    func testOutboxRetainsOriginalEventAfterFailuresAndNeverRepeatsFirstLaunch() throws {
        let root = try self.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("installation.sqlite3")
        let first = Date(timeIntervalSince1970: 1_735_689_600)
        let event: AnalyticsOutboxItem
        do {
            let database = try AnalyticsDatabase(url: url, distinctID: "", appVersion: "0.4.2")
            try database.recordInstallation(firstLaunchIsGuest: true, confirmedGuestMode: nil, at: first)
            event = try XCTUnwrap(database.readyOutbox(limit: 1, at: first).first)
            try database.completeUpload(ids: [event.id], status: nil, at: first, keepRejected: true)
            XCTAssertTrue(try database.readyOutbox(limit: 1, at: first).isEmpty)
        }

        let reopened = try AnalyticsDatabase(url: url, distinctID: "", appVersion: "0.4.3")
        let retryAt = first.addingTimeInterval(60)
        let retried = try XCTUnwrap(reopened.readyOutbox(limit: 1, at: retryAt).first)
        XCTAssertEqual(retried.id, event.id)
        XCTAssertEqual(retried.payload, event.payload)
        try reopened.completeUpload(ids: [event.id], status: 400, at: retryAt, keepRejected: true)
        XCTAssertTrue(try reopened.readyOutbox(limit: 1, at: retryAt).isEmpty)

        let muchLater = first.addingTimeInterval(60 * 86_400)
        XCTAssertEqual(try reopened.readyOutbox(limit: 1, at: muchLater).first?.id, event.id)
        try reopened.completeUpload(ids: [event.id], status: 200, at: muchLater, keepRejected: true)
        try reopened.recordInstallation(firstLaunchIsGuest: true, confirmedGuestMode: true, at: muchLater)
        XCTAssertFalse(try reopened.hasPendingOutboxItems())
    }

    func testUndeliverableQueuedRowDoesNotBlockTheInstallationEventAndIsRemoved() async throws {
        let root = try self.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("installation.sqlite3")
        _ = try AnalyticsDatabase(url: url, distinctID: "", appVersion: "0.4.1")
        // A row from another build whose event this build no longer approves.
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &connection), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(connection, """
            INSERT INTO outbox (event_id, event_name, payload, created_at)
            VALUES ('legacy-event', 'retired_daily_summary',
                    CAST('{"event":"retired_daily_summary","properties":{}}' AS BLOB), 1)
            """, nil, nil, nil), SQLITE_OK)
        sqlite3_close(connection)

        let transport = CapturedInstallationBatches()
        let service = self.installation(url, version: "0.4.2", transport: transport)
        await service.record(firstLaunchIsGuest: true, confirmedGuestMode: nil, sequence: 1)

        let events = try await self.events(from: transport)
        XCTAssertEqual(events.map(\.name), [.installationFirstLaunch])
        XCTAssertFalse(try AnalyticsDatabase(url: url, distinctID: "", appVersion: "0.4.2").hasPendingOutboxItems())
    }

    @MainActor
    func testOnlyCommittedPrivateProfilesReportTheirGuestMode() async throws {
        let root = try self.makeTemporaryDirectory()
        let previous = PrivateProfileStorage.current
        let previousAdmitted = PrivateProfileStorage.acceptsNewWork
        defer {
            PrivateProfileStorage.select(previous)
            if !previousAdmitted { PrivateProfileStorage.closeAdmission() }
            try? FileManager.default.removeItem(at: root)
        }
        let guest = try PrivateProfileStorage.proposed(context: nil, generation: UUID(), legacyRootDirectory: root)
        PrivateProfileStorage.select(guest)
        let profiles = PrivateProfileService()
        let account = AccountContext(identity: .init(
            issuer: "https://synthetic.invalid", subject: "synthetic", internalUserID: "synthetic"
        ), organizationID: nil, workspaceID: nil, generation: UUID())
        var observedModes: [Bool] = []
        var rejectAccountActivation = true
        try profiles.configure(isBusy: { false }, prepare: {}, activate: { proposed in
            XCTAssertFalse(PrivateProfileStorage.acceptsNewWork)
            if !proposed.isGuest, rejectAccountActivation { throw AccountError.isolationRequired }
        }, didCommit: { committed in
            XCTAssertTrue(PrivateProfileStorage.acceptsNewWork)
            XCTAssertEqual(PrivateProfileStorage.current, committed)
            observedModes.append(committed.isGuest)
        })

        do {
            try await profiles.transition(from: nil, to: account, generation: account.generation)
            XCTFail("Failed activation must not commit an account")
        } catch {
            XCTAssertEqual(error as? AccountError, .isolationRequired)
        }
        XCTAssertTrue(observedModes.isEmpty)

        rejectAccountActivation = false
        try await profiles.transition(from: nil, to: account, generation: account.generation)
        try await profiles.transition(from: account, to: nil, generation: UUID())
        XCTAssertEqual(observedModes, [false, true])
    }

    func testUnconfiguredBuildDoesNotCreateInstallationIdentity() async throws {
        let root = try self.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("installation.sqlite3")
        let transport = CapturedInstallationBatches()
        let disabled = InstallationAnalytics(databaseURL: url, config: AnalyticsConfig.from(info: [:]), appVersion: "0.4.2") {
            items, config in
            try await transport.send(items, config)
        }
        await disabled.record(firstLaunchIsGuest: true, confirmedGuestMode: nil, sequence: 1)

        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        let events = try await self.events(from: transport)
        XCTAssertTrue(events.isEmpty)
    }

    func testFailedUploadsAndUnusableStoreAreLoggedWithCodesOnly() async throws {
        let root = try self.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let lines = LoggedLines()
        let outcomes: [Result<Int, URLError>] = [.success(503), .failure(URLError(.notConnectedToInternet)), .success(200)]
        for (index, outcome) in outcomes.enumerated() {
            let url = root.appendingPathComponent("installation-\(index).sqlite3")
            let installation = InstallationAnalytics(databaseURL: url, config: self.config, appVersion: "0.4.2",
                                                     send: { _, _ in try outcome.get() }, log: { lines.append($0) })
            await installation.record(firstLaunchIsGuest: true, confirmedGuestMode: nil, sequence: 1)
        }
        XCTAssertEqual(lines.all, [
            "Analytics upload outcome=failed queue=installation httpStatus=503",
            "Analytics upload outcome=failed queue=installation errorCode=\(NSURLErrorDomain).\(URLError.notConnectedToInternet.rawValue)",
        ])

        let blocker = root.appendingPathComponent("not-a-directory")
        try Data().write(to: blocker)
        let unusable = InstallationAnalytics(databaseURL: blocker.appendingPathComponent("installation.sqlite3"), config: self.config,
                                             appVersion: "0.4.2", send: { _, _ in
            XCTFail("Nothing can be uploaded without a store")
            return 200
        }, log: { lines.append($0) })
        await unusable.record(firstLaunchIsGuest: true, confirmedGuestMode: nil, sequence: 1)
        XCTAssertEqual(lines.all.count, 3)
        XCTAssertTrue(lines.all.last?.hasPrefix("Analytics store outcome=failed queue=installation operation=flush errorCode=") == true,
                      lines.all.last ?? "")
        XCTAssertFalse(lines.all.joined().contains(root.path), "Paths stay out of the log")
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func installation(
        _ url: URL, version: String, transport: CapturedInstallationBatches
    ) -> InstallationAnalytics {
        InstallationAnalytics(databaseURL: url, config: self.config, appVersion: version) { items, config in
            try await transport.send(items, config)
        }
    }

    private func events(from transport: CapturedInstallationBatches) async throws -> [InstallationEvent] {
        let requests = await transport.bodies
        return try requests.flatMap { bytes in
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            let batch = try XCTUnwrap(object["batch"] as? [[String: Any]])
            return try batch.map { row in
                let name = try XCTUnwrap(row["event"] as? String)
                let properties = try XCTUnwrap(row["properties"] as? [String: Any])
                XCTAssertEqual(properties["$process_person_profile"] as? Bool, false)
                XCTAssertNil(properties["account_id"])
                XCTAssertNil(properties["ram_gb"])
                XCTAssertNil(properties["chip"])
                return InstallationEvent(
                    name: try XCTUnwrap(AnalyticsEvent(rawValue: name)),
                    distinctID: try XCTUnwrap(properties["distinct_id"] as? String),
                    isGuest: try XCTUnwrap(properties["is_guest"] as? Bool),
                    appVersion: try XCTUnwrap(properties["app_version"] as? String)
                )
            }
        }
    }
}

private struct InstallationEvent {
    let name: AnalyticsEvent
    let distinctID: String
    let isGuest: Bool
    let appVersion: String
}

private actor CapturedInstallationBatches {
    private(set) var bodies: [Data] = []

    func send(_ items: [AnalyticsOutboxItem], _ config: AnalyticsConfig) throws -> Int {
        let request = try AnalyticsUploadTransport.request(items: items, config: config)
        self.bodies.append(try XCTUnwrap(request.httpBody))
        return 200
    }
}

private final class LoggedLines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    var all: [String] { self.lock.withLock { self.lines } }

    func append(_ line: String) { self.lock.withLock { self.lines.append(line) } }
}
