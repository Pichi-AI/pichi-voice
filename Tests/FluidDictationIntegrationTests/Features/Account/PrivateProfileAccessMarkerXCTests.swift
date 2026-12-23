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

    /// Nothing follows a quit, so a window that never lets go of its readers must not hold it. What the person just typed
    /// is saved, the account is hidden from the helper, and the log still takes the lines of the other quit steps.
    func testQuitSavesAndHidesAnAccountWithoutWaitingForItsReaders() async throws {
        let account = try self.profile(context: self.accountContext())
        PrivateProfileStorage.select(account)
        try PrivateProfileStorage.persistAccessMarker(account)
        let (session, profiles) = try self.composition(isBusy: { true }, endsWithProcess: true)
        let typing = TypingWindow(), stuck = StuckWindow()
        profiles.register(typing)
        profiles.register(stuck)
        let write = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(100))
            typing.finishedWrite = true
            profiles.finishPrivateWrite(id: account.generation)
        }
        profiles.retainPrivateWrite(write, id: account.generation)

        let quit = Task { @MainActor in await session.shutdown(); return true }
        let inTime = Task { @MainActor in
            for _ in 0..<200 where !typing.quitReturned { try? await Task.sleep(for: .milliseconds(10)) }
            return typing.quitReturned
        }
        Task { @MainActor in typing.quitReturned = await quit.value }
        let returned = await inTime.value

        XCTAssertTrue(returned, "The quit waited for a window that never answers")
        XCTAssertEqual(typing.saves, 1, "The last edits are saved while the profile still takes them")
        XCTAssertTrue(typing.finishedWrite, "A dictation result being written is finished")
        XCTAssertFalse(stuck.wasAsked, "A quit does not ask the windows to let go")
        XCTAssertFalse(PrivateProfileStorage.acceptsNewWork)
        XCTAssertFalse(self.helperMayRead)
        XCTAssertTrue(PrivateProfileStorage.current.isReadable, "A concealed profile writes no log lines")
        stuck.release()
        _ = await quit.value
    }

    func testAQuitThatEndsWithTheProcessKeepsTheGuestReadable() async throws {
        try PrivateProfileStorage.persistAccessMarker(PrivateProfileStorage.current)
        let (session, _) = try self.composition(isBusy: { true }, endsWithProcess: true)

        await session.shutdown()

        XCTAssertTrue(self.helperMayRead)
        XCTAssertFalse(PrivateProfileStorage.acceptsNewWork)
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

    private func composition(isBusy: @escaping @MainActor () -> Bool = { false }, endsWithProcess: Bool = false,
                             prepare: @escaping @MainActor () async throws -> Void = {}) throws
        -> (AccountSessionService, PrivateProfileService) {
        let profiles = PrivateProfileService()
        try profiles.configure(isBusy: isBusy, prepare: prepare, activate: { _ in }, endsWithProcess: endsWithProcess)
        let session = AccountSessionService(configuration: nil, browser: SyntheticMarkerBrowser(),
            transport: SyntheticMarkerTransport(), credentials: SyntheticMarkerCredentials())
        try session.installLifecycle(profiles)
        return (session, profiles)
    }
}

@MainActor private final class TypingWindow: PrivateProfileTransitionSaving {
    private(set) var saves = 0
    var finishedWrite = false
    var quitReturned = false

    func saveBeforePrivateProfileTransition() async {
        if PrivateProfileStorage.acceptsNewWork { self.saves += 1 }
    }

    func prepareForPrivateProfileTransition() async throws {}
}

@MainActor private final class StuckWindow: PrivateProfileTransitionParticipant {
    private(set) var wasAsked = false
    private var waiting: CheckedContinuation<Void, Never>?

    func prepareForPrivateProfileTransition() async throws {
        self.wasAsked = true
        await withCheckedContinuation { self.waiting = $0 }
    }

    func release() {
        self.waiting?.resume()
        self.waiting = nil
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
