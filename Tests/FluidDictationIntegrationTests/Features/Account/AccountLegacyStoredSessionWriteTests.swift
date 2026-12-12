@testable import FluidVoice_Debug
import Foundation
import XCTest

/// A protected legacy request saves the session envelope only when its data changed.
/// The Keychain item is device-only and readable while unlocked, so a needless rewrite
/// would fail the request whenever the Keychain is locked.
@MainActor
final class AccountLegacyStoredSessionWriteTests: XCTestCase {
    private static let configuration = LegacyAccountConfiguration(
        apiBaseURL: URL(string: "https://legacy.example")!, bundleIdentifier: "ai.synthetic.voice")

    private var transport: StoredSessionTransport!
    private var store: StoredSessionStore!
    private var service: AccountSessionService!

    override func setUp() async throws {
        self.transport = StoredSessionTransport()
        self.store = StoredSessionStore()
        self.service = AccountSessionService(configuration: nil, browser: StoredSessionBrowser(),
            transport: StoredSessionOIDC(), credentials: StoredSessionGrants(), lifecycle: StoredSessionLifecycle(),
            restoration: AccountRestorationPolicy(), legacyConfiguration: Self.configuration,
            legacyTransport: self.transport, legacyCredentials: self.store)
        await self.service.signIn(email: "synthetic@example.invalid", password: "synthetic-only")
        XCTAssertEqual(self.service.state, .signedIn)
        XCTAssertEqual(self.service.context?.workspaceID, "9")
        let saves = await self.store.saveAttempts
        XCTAssertEqual(saves, 1, "Sign-in stores the verified session once")
    }

    override func tearDown() async throws {
        await self.service?.shutdown()
        self.service = nil; self.store = nil; self.transport = nil
    }

    private func upload() async throws -> LegacyAccountHTTPResponse {
        var request = URLRequest(url: Self.configuration.apiBaseURL.appendingPathComponent("api/recordings/transcript"))
        request.httpMethod = "POST"
        request.httpBody = Data("{}".utf8)
        return try await self.service.performAuthorizedLegacyRequest(for: XCTUnwrap(self.service.context), request: request)
    }

    func testUnchangedSessionIsNotRewrittenAndPassesALockedKeychain() async throws {
        let stored = await self.store.session
        let first = try await self.upload()
        XCTAssertEqual(first.status, 202)
        var saves = await self.store.saveAttempts
        XCTAssertEqual(saves, 1, "An unchanged session is not written again")

        await self.store.lockSaves(true)
        let second = try await self.upload()
        XCTAssertEqual(second.status, 202, "The request goes through while the Keychain is locked")
        saves = await self.store.saveAttempts
        let uploads = await self.transport.uploads
        let current = await self.store.session
        XCTAssertEqual(saves, 1, "No Keychain write is attempted for unchanged data")
        XCTAssertEqual(uploads, 2)
        XCTAssertEqual(current, stored, "The stored envelope keeps its bytes")
        XCTAssertFalse(self.service.isAwaitingProtectedData)
        XCTAssertEqual(self.service.state, .signedIn)
    }

    func testChangedSessionIsStillSaved() async throws {
        await self.transport.renameWorkspace("Renamed")
        _ = try await self.upload()
        let saves = await self.store.saveAttempts
        let stored = await self.store.session
        XCTAssertEqual(saves, 2, "Changed session data is saved")
        XCTAssertEqual(stored?.snapshot.organizations.first?.workspaces.first?.name, "Renamed")
    }

    func testChangedSessionWithALockedKeychainStillFailsTheRequest() async throws {
        let stored = await self.store.session
        await self.transport.renameWorkspace("Renamed")
        await self.store.lockSaves(true)
        do {
            _ = try await self.upload()
            XCTFail("A failed save of changed data must stop the request")
        } catch is ProtectedDataAccessError {}
        let uploads = await self.transport.uploads
        let current = await self.store.session
        XCTAssertEqual(uploads, 0, "Nothing is sent while changed data cannot be saved")
        XCTAssertEqual(current, stored)
        XCTAssertTrue(self.service.isAwaitingProtectedData, "The session waits for the Keychain to unlock")
        XCTAssertEqual(self.service.state, .signedIn)

        await self.store.lockSaves(false)
        await self.service.restoreAfterProtectedDataAvailable()
        let saved = await self.store.session
        XCTAssertFalse(self.service.isAwaitingProtectedData)
        XCTAssertEqual(saved?.snapshot.organizations.first?.workspaces.first?.name, "Renamed",
                       "The pending changed data is saved after unlock")
        _ = try await self.upload()
        let resumed = await self.transport.uploads
        XCTAssertEqual(resumed, 1)
    }

    /// The network returning ends the wait for server validation with a full account read.
    /// Unchanged data is not written again, so a locked Keychain does not hold the session.
    func testConnectivityRevalidationOfUnchangedSessionPassesALockedKeychain() async throws {
        let stored = await self.store.session
        try await self.dropConnectivityDuringUpload()

        await self.transport.setOffline(false)
        await self.store.lockSaves(true)
        await self.service.restoreAfterConnectivity()
        var saves = await self.store.saveAttempts
        XCTAssertEqual(saves, 1, "Revalidation of unchanged data attempts no Keychain write")
        XCTAssertFalse(self.service.isAwaitingProtectedData)
        XCTAssertFalse(self.service.isAwaitingLegacyServerValidation)

        let response = try await self.upload()
        XCTAssertEqual(response.status, 202, "The upload resumes while the Keychain is locked")
        saves = await self.store.saveAttempts
        let current = await self.store.session
        XCTAssertEqual(saves, 1)
        XCTAssertEqual(current, stored)
    }

    func testConnectivityRevalidationOfChangedSessionWithALockedKeychainStillWaits() async throws {
        let stored = await self.store.session
        try await self.dropConnectivityDuringUpload()

        await self.transport.renameWorkspace("Renamed")
        await self.transport.setOffline(false)
        await self.store.lockSaves(true)
        await self.service.restoreAfterConnectivity()
        XCTAssertTrue(self.service.isAwaitingProtectedData, "Changed data waits until it can be saved")
        var current = await self.store.session
        XCTAssertEqual(current, stored)
        do {
            _ = try await self.upload()
            XCTFail("A failed save of changed data must stop the request")
        } catch is ProtectedDataAccessError {}
        var uploads = await self.transport.uploads
        XCTAssertEqual(uploads, 0, "Nothing is sent while changed data cannot be saved")

        await self.store.lockSaves(false)
        await self.service.restoreAfterProtectedDataAvailable()
        current = await self.store.session
        XCTAssertFalse(self.service.isAwaitingProtectedData)
        XCTAssertEqual(current?.snapshot.organizations.first?.workspaces.first?.name, "Renamed")
        _ = try await self.upload()
        uploads = await self.transport.uploads
        XCTAssertEqual(uploads, 1)
    }

    /// An upload that meets no network leaves the session waiting for server validation.
    private func dropConnectivityDuringUpload() async throws {
        await self.transport.setOffline(true)
        do {
            _ = try await self.upload()
            XCTFail("An offline request must not succeed")
        } catch is LegacyAccountConnectivityFailure {}
        XCTAssertTrue(self.service.isAwaitingLegacyServerValidation)
        XCTAssertEqual(self.service.state, .signedIn)
    }

    func testSameSessionIgnoresOnlyTheVerificationTime() throws {
        let now = Date()
        let cookie = LegacyAccountCookie(value: "synthetic", receivedAt: now, expiresAt: now.addingTimeInterval(3600))
        let snapshot = StoredSessionTransport.snapshot(workspaceName: "Demo")
        func envelope(cookie: LegacyAccountCookie = cookie, snapshot: AccountSnapshot = snapshot,
                      verifiedAt: Date = now, workspaceID: String? = "9") -> LegacyAccountStoredSession {
            LegacyAccountStoredSession(schemaVersion: 1, configuration: Self.configuration, cookie: cookie,
                snapshot: snapshot, verifiedAt: verifiedAt, organizationID: workspaceID == nil ? nil : "7", workspaceID: workspaceID)
        }
        let original = envelope()
        XCTAssertTrue(original.holdsSameSession(as: envelope(verifiedAt: now.addingTimeInterval(30))))
        let refreshed = LegacyAccountCookie(value: "synthetic-refreshed", receivedAt: now, expiresAt: now.addingTimeInterval(3600))
        XCTAssertFalse(original.holdsSameSession(as: envelope(cookie: refreshed)))
        XCTAssertFalse(original.holdsSameSession(as: envelope(snapshot: StoredSessionTransport.snapshot(workspaceName: "Other"))))
        XCTAssertFalse(original.holdsSameSession(as: envelope(workspaceID: nil)))
    }
}

private actor StoredSessionTransport: LegacyAccountTransporting {
    private var workspaceName = "Demo"
    private var cookie: LegacyAccountCookie?
    private var offline = false
    private(set) var uploads = 0

    nonisolated static func snapshot(workspaceName: String) -> AccountSnapshot {
        AccountSnapshot(schemaVersion: 1, account: .init(id: "41", displayName: "Synthetic", email: nil),
            identity: .init(issuer: "", subject: "", legacyOrigin: "https://legacy.example"),
            organizations: [.init(id: "7", name: "Demo",
                workspaces: [.init(id: "9", name: workspaceName, capabilities: ["recordings:import"])])],
            activeOrganizationID: "7")
    }

    func renameWorkspace(_ name: String) { self.workspaceName = name }
    func setOffline(_ offline: Bool) { self.offline = offline }
    func login(email: String, password: String, captchaToken: String?) -> AccountSnapshot {
        self.cookie = .init(value: "synthetic-cookie", receivedAt: Date(), expiresAt: Date().addingTimeInterval(3600))
        return Self.snapshot(workspaceName: self.workspaceName)
    }
    func account() throws -> AccountSnapshot { try self.read() }
    func account(validatingWorkspace workspaceID: String, editable: Set<String>) throws -> AccountSnapshot {
        try self.read()
    }
    private func read() throws -> AccountSnapshot {
        if self.offline { throw LegacyAccountConnectivityFailure.unavailable }
        return Self.snapshot(workspaceName: self.workspaceName)
    }
    func switchOrganization(_ organizationID: String) -> AccountSnapshot { Self.snapshot(workspaceName: self.workspaceName) }
    func perform(_ request: URLRequest) -> LegacyAccountHTTPResponse {
        self.uploads += 1
        return .init(status: 202, body: Data("{}".utf8), retryAfter: nil)
    }
    func logout() {}
    func clearSession() { self.cookie = nil }
    func shutdown() {}
    func sessionCookie() -> LegacyAccountCookie? { self.cookie }
    func restoreSession(_ cookie: LegacyAccountCookie) { self.cookie = cookie }
    func refreshSession() {}
}

private actor StoredSessionStore: LegacyAccountSessionStoring {
    private(set) var session: LegacyAccountStoredSession?
    private(set) var saveAttempts = 0
    private var savesLocked = false

    func lockSaves(_ locked: Bool) { self.savesLocked = locked }
    func load() -> LegacyAccountStoredSession? { self.session }
    func save(_ session: LegacyAccountStoredSession) throws {
        self.saveAttempts += 1
        if self.savesLocked { throw ProtectedDataAccessError.temporarilyUnavailable }
        self.session = session
    }
    func clear() { self.session = nil }
}

@MainActor private final class StoredSessionLifecycle: AccountSessionLifecycle {
    var isAccountIsolationReady = true
    func transition(from: AccountContext?, to: AccountContext?, generation: UUID) {}
}

@MainActor private final class StoredSessionBrowser: AccountBrowserAuthenticating {
    func authenticate(url: URL, callbackScheme: String) throws -> URL { throw AccountError.unconfigured }
    func cancel() {}
}

private actor StoredSessionGrants: AccountCredentialStoring {
    func load() -> AccountGrant? { nil }
    func save(_ grant: AccountGrant) throws { throw AccountError.unconfigured }
    func clear() {}
}

private struct StoredSessionOIDC: AccountTransporting {
    func authorizationURL(state: String, nonce: String, challenge: String) throws -> URL { throw AccountError.unconfigured }
    func exchange(code: String, verifier: String, nonce: String) throws -> AccountTokenResponse { throw AccountError.unconfigured }
    func refresh(_ grant: AccountGrant) throws -> AccountTokenResponse { throw AccountError.unconfigured }
    func account(accessToken: String) throws -> AccountSnapshot { throw AccountError.unconfigured }
    func revoke(refreshToken: String) throws { throw AccountError.unconfigured }
}
