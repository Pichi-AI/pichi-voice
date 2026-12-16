@testable import FluidVoice_Debug
import Darwin
import Foundation
import XCTest

/// The meeting helper reads only the access marker on disk. A quit must not leave a guest hidden
/// from it, and the next launch must repeat what the app shows.
@MainActor final class PrivateProfileAccessMarkerXCTests: XCTestCase {
    private var original: PrivateProfileSnapshot?
    private var root = URL(fileURLWithPath: "/")

    override func setUp() async throws {
        try await super.setUp()
        self.original = PrivateProfileStorage.current
        // The helper refuses symlinked path components, and the temporary directory has one.
        let physical = try XCTUnwrap(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(physical) }
        self.root = URL(fileURLWithPath: String(cString: physical), isDirectory: true)
            .appendingPathComponent("access-marker-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: self.root, withIntermediateDirectories: true)
        try PrivateProfileStorage.select(self.profile(context: nil))
    }

    override func tearDown() async throws {
        if let original { PrivateProfileStorage.select(original) }
        try? FileManager.default.removeItem(at: self.root)
        try await super.tearDown()
    }

    func testLaunchReopensAGuestLeftHidden() async throws {
        try self.persistHiddenMarker()
        XCTAssertFalse(self.helperMayRead)
        let (session, _) = try self.composition()

        await session.restore()

        XCTAssertTrue(self.helperMayRead)
    }

    func testLaunchKeepsAConcealedProfileHidden() async throws {
        try self.persistHiddenMarker()
        PrivateProfileStorage.conceal(generation: UUID())
        let (session, _) = try self.composition()

        await session.restore()

        XCTAssertFalse(self.helperMayRead)
    }

    func testQuitWithAFailingTransitionKeepsTheGuestReadable() async throws {
        try PrivateProfileStorage.persistAccessMarker(PrivateProfileStorage.current)
        let (session, _) = try self.composition(prepare: { throw AccountError.credentialsUnavailable })

        await session.shutdown()

        XCTAssertTrue(self.helperMayRead)
    }

    func testQuitWhileBusyKeepsTheGuestReadable() async throws {
        try PrivateProfileStorage.persistAccessMarker(PrivateProfileStorage.current)
        let (session, _) = try self.composition(isBusy: { true })

        await session.shutdown()

        XCTAssertTrue(self.helperMayRead)
    }

    /// The process may be gone before the transition returns, so nothing after it can be relied on.
    func testGuestStaysReadableWhileTheQuitTransitionIsStillRunning() async throws {
        try PrivateProfileStorage.persistAccessMarker(PrivateProfileStorage.current)
        let entered = expectation(description: "quit transition reached its sources")
        var release: CheckedContinuation<Void, Never>?
        let (session, _) = try self.composition(prepare: {
            await withCheckedContinuation { continuation in
                release = continuation
                entered.fulfill()
            }
        })

        let quit = Task { await session.shutdown() }
        await fulfillment(of: [entered], timeout: 10)

        XCTAssertTrue(self.helperMayRead)
        release?.resume()
        await quit.value
        XCTAssertTrue(self.helperMayRead)
    }

    func testQuitNeverReopensAnAccountProfile() async throws {
        let account = try self.profile(context: self.accountContext())
        PrivateProfileStorage.select(account)
        try PrivateProfileStorage.persistAccessMarker(account)
        XCTAssertFalse(self.helperMayRead)
        let (session, _) = try self.composition(prepare: { throw AccountError.credentialsUnavailable })

        await session.shutdown()

        XCTAssertFalse(self.helperMayRead)
    }

    func testSwitchingAccountsStillHidesTheGuestWhileItRuns() async throws {
        try PrivateProfileStorage.persistAccessMarker(PrivateProfileStorage.current)
        let (_, profiles) = try self.composition(prepare: { throw AccountError.credentialsUnavailable })
        let context = self.accountContext()

        do {
            try await profiles.transition(from: nil, to: context, generation: context.generation)
            XCTFail("A failed source switch must throw")
        } catch {}

        XCTAssertFalse(self.helperMayRead)
    }

    private var helperMayRead: Bool {
        (try? FluidServeMeetings.guestAccessToken(root: self.root.appendingPathComponent("Meetings"))) != nil
    }

    private func profile(context: AccountContext?) throws -> PrivateProfileSnapshot {
        try PrivateProfileStorage.proposed(context: context, generation: UUID(), legacyRootDirectory: self.root)
    }

    private func accountContext() -> AccountContext {
        AccountContext(identity: AccountIdentity(issuer: "https://synthetic.invalid", subject: "subject",
            internalUserID: "synthetic"), organizationID: nil, workspaceID: nil, generation: UUID())
    }

    private func persistHiddenMarker() throws {
        let current = PrivateProfileStorage.current
        try PrivateProfileStorage.persistAccessMarker(.init(id: current.id, context: current.context,
            generation: current.generation, rootDirectory: current.rootDirectory,
            legacyRootDirectory: current.legacyRootDirectory, isReadable: false))
    }

    private func composition(isBusy: @escaping @MainActor () -> Bool = { false },
                             prepare: @escaping @MainActor () async throws -> Void = {}) throws
        -> (AccountSessionService, PrivateProfileService) {
        let profiles = PrivateProfileService()
        try profiles.configure(isBusy: isBusy, prepare: prepare, activate: { _ in })
        let session = AccountSessionService(configuration: nil, browser: SyntheticMarkerBrowser(),
            transport: SyntheticMarkerTransport(), credentials: SyntheticMarkerCredentials())
        try session.installLifecycle(profiles)
        return (session, profiles)
    }
}

@MainActor private final class SyntheticMarkerBrowser: AccountBrowserAuthenticating {
    func authenticate(url: URL, callbackScheme: String) async throws -> URL { throw AccountError.unconfigured }
    func authenticate(url: URL, callbackScheme: String, requiresExplicitIdentity: Bool) async throws -> URL {
        throw AccountError.unconfigured
    }
    func cancel() {}
}

private nonisolated struct SyntheticMarkerTransport: AccountTransporting {
    func authorizationURL(state: String, nonce: String, challenge: String) async throws -> URL { throw AccountError.unconfigured }
    func exchange(code: String, verifier: String, nonce: String) async throws -> AccountTokenResponse { throw AccountError.unconfigured }
    func refresh(_ grant: AccountGrant) async throws -> AccountTokenResponse { throw AccountError.unconfigured }
    func account(accessToken: String) async throws -> AccountSnapshot { throw AccountError.unconfigured }
    func revoke(refreshToken: String) async throws {}
}

private nonisolated struct SyntheticMarkerCredentials: AccountCredentialStoring {
    func load() async throws -> AccountGrant? { nil }
    func save(_ grant: AccountGrant) async throws {}
    func clear() async throws {}
}
