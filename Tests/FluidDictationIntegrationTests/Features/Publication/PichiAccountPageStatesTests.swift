@testable import FluidVoice_Debug
import AppKit
import SwiftUI
import XCTest

/// Pichi: the account page as a person goes through it, in Russian: signing in and giving up on it, a workspace that
/// is added later, a session the server ended, and a sign-out that could not clean up at first.
@MainActor
final class PichiAccountPageStatesTests: XCTestCase {
    private var flow: CloudRetryFlow!
    private var browser: AccountPageBrowser!
    private var server: AccountPageServer!
    private var credentials: AccountPageCredentials!

    override func setUp() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        self.browser = AccountPageBrowser()
        self.server = AccountPageServer()
        self.credentials = AccountPageCredentials()
        let root = PichiMeetingUIFixtures.temporaryDirectory("PichiAccountPageStatesTests")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let previous = PrivateProfileStorage.current
        PrivateProfileStorage.select(try PrivateProfileStorage.proposed(context: nil, generation: UUID(), legacyRootDirectory: root))
        let profiles = PrivateProfileService()
        try profiles.configure(isBusy: { false }, prepare: {}, activate: { _ in })
        let account = AccountSessionService(
            configuration: AccountConfiguration(
                issuer: AccountPageServer.issuer, apiBaseURL: URL(string: "https://api.example")!, clientID: "test", apiAudience: "test",
                bundleIdentifier: "ai.synthetic.voice"
            ),
            browser: self.browser, transport: self.server, credentials: self.credentials, lifecycle: profiles
        )
        self.flow = try await CloudRetryFlow.idle(root: root, previous: previous, profiles: profiles, account: account)
    }

    override func tearDown() async throws {
        await self.flow.stop()
        self.flow.remove()
        self.flow = nil
    }

    func testThePageLeadsThroughEveryStateOfAnAccount() async throws {
        try await PichiInterfaceLanguageOverride.run(.russian) {
            let account = self.flow.account
            let page = DesktopAccountView(account: account, publication: self.flow.service, signOut: { await account.logout() }, profiles: self.flow.profiles)
            let host = PichiMeetingUIHost(page.padding(20).environment(\.locale, AppLocalization.locale), size: NSSize(width: 640, height: 720))
            defer { host.close() }

            // The browser is open. The person thinks better of it.
            await self.press("Войти", in: host)
            await self.expect("Выполняется вход", in: host)
            await self.press("Отменить вход", in: host)
            await self.expect("Вход необязателен. Записывать и экспортировать можно без аккаунта.", in: host)
            XCTAssertEqual(account.state, .signedOut)

            // The second time they finish. Nobody has given them a workspace yet.
            self.browser.answers = true
            await host.settle(timeout: 5) { account.isSignInAvailable }
            await self.press("Войти", in: host)
            await self.expect("Мария Ёлкина", in: host)
            await self.expect("Для этого аккаунта нет доступных рабочих пространств. Вы можете продолжать запись на этом устройстве.", in: host)

            // Somebody has. The page learns it with the next request to the server and lets them choose.
            await self.server.give(workspaces: ["Продажи", "Поддержка"])
            await self.waitUntilSettled(in: host)
            _ = try await account.authorizedAccess(for: XCTUnwrap(account.context))
            await self.expect("Выберите рабочее пространство", in: host)
            // The page follows the account a moment later: the menu is switched on, and lines above it come and go.
            @MainActor func menu() -> NSObject? { AccessibilityTree.menus(under: host.view).first { $0.name == "Выберите рабочее пространство" }?.menu }
            var frame = NSRect.zero
            let isReady = await host.settle(timeout: 5) {
                guard account.isSignInAvailable, let menu = menu(), AccessibilityTree.isEnabled(menu) == true else { return false }
                defer { frame = AccessibilityTree.frame(of: menu) }
                return frame == AccessibilityTree.frame(of: menu)
            }
            XCTAssertTrue(isReady, host.dump())
            frame = host.window.convertFromScreen(frame)
            let offered = host.chooseFromMenu(at: NSPoint(x: frame.midX, y: frame.midY)) { $0.firstIndex { $0.title == "Поддержка" } }
            XCTAssertEqual(offered, ["Ромашка", "Продажи", "Поддержка"])
            await self.expect("Ромашка / Поддержка", in: host)
            XCTAssertEqual(account.context?.workspaceID, "2")

            // The server ended the session: the page says so and offers every way on.
            await self.server.end()
            await self.waitUntilSettled(in: host)
            do {
                _ = try await account.authorizedAccess(for: XCTUnwrap(account.context))
                XCTFail("The session is over")
            } catch {}
            await self.expect("Войдите снова, чтобы восстановить подключение к аккаунту.", in: host)
            for button in ["Войти снова", "Сменить аккаунт", "Выйти"] { await self.expect(button, in: host) }

            // The keychain refuses to forget the session, so the page keeps the way out open until it has.
            await self.credentials.refuse(true)
            await self.press("Выйти", in: host)
            await self.expect("Не удалось завершить очистку данных аккаунта. Повторите выход, прежде чем войти снова.", in: host)
            await self.expect("Вход пока недоступен. Вы можете продолжать пользоваться приложением на этом устройстве.", in: host)
            await self.credentials.refuse(false)
            await self.press("Выйти", in: host)
            await host.settle(timeout: 5) { account.isSignInAvailable }
            XCTAssertTrue(account.isSignInAvailable, "After the clean-up the person can sign in again")
            XCTAssertNil(account.presentationError)
        }
    }

    /// The page shows a new account or workspace a moment before the command behind it has ended. Until then the account
    /// refuses requests as stale.
    private func waitUntilSettled(in host: PichiMeetingUIHost, line: UInt = #line) async {
        let account = self.flow.account
        let isSettled = await host.settle(timeout: 5) { account.context.map(account.isCurrent) == true }
        XCTAssertTrue(isSettled, "The account takes requests", line: line)
    }

    /// Presses a button once the page has finished what came before. Until then it is switched off.
    private func press(_ name: String, in host: PichiMeetingUIHost, line: UInt = #line) async {
        await host.settle(timeout: 10) {
            AccessibilityTree.elements(labelled: name, under: host.view).first.flatMap(AccessibilityTree.isEnabled) == true
        }
        let button = AccessibilityTree.elements(labelled: name, under: host.view).first
        XCTAssertEqual(button.flatMap(AccessibilityTree.isEnabled), true, "\(name) can be pressed", line: line)
        await host.press(name, line: line)
    }

    private func expect(_ text: String, in host: PichiMeetingUIHost, file: StaticString = #filePath, line: UInt = #line) async {
        let isShown = await host.settle(timeout: 5) { AccessibilityTree.texts(under: host.view).contains(text) }
        XCTAssertTrue(isShown, "The page lacks “\(text)” and says \(AccessibilityTree.texts(under: host.view).sorted())", file: file, line: line)
    }
}

/// The browser window of the sign-in. It stays open until the person finishes or the app closes it.
@MainActor
private final class AccountPageBrowser: AccountBrowserAuthenticating {
    var answers = false
    private var isClosed = false

    func authenticate(url: URL, callbackScheme: String) async throws -> URL {
        self.isClosed = false
        while !self.answers {
            if self.isClosed { throw CancellationError() }
            try await Task.sleep(for: .milliseconds(10))
        }
        let state = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "state" }
        var callback = URLComponents(string: callbackScheme + ":/oauth/callback")!
        callback.queryItems = [URLQueryItem(name: "state", value: state?.value), URLQueryItem(name: "code", value: "test")]
        return callback.url!
    }

    func cancel() { self.isClosed = true }
}

private actor AccountPageServer: AccountTransporting {
    static let issuer = URL(string: "https://identity.example/realms/test")!
    private var workspaces: [AccountSnapshot.Workspace] = []
    private var isOver = false

    func give(workspaces names: [String]) {
        self.workspaces = names.enumerated().map { .init(id: String($0.offset + 1), name: $0.element, capabilities: []) }
    }

    func end() { self.isOver = true }

    func authorizationURL(state: String, nonce _: String, challenge _: String) async throws -> URL {
        var url = URLComponents(string: "https://identity.example/authorize")!
        url.queryItems = [URLQueryItem(name: "state", value: state)]
        return url.url!
    }

    /// Each answer is about to expire, so the app asks again before every request.
    func exchange(code _: String, verifier _: String, nonce _: String) async throws -> AccountTokenResponse {
        .init(accessToken: "test", refreshToken: "test", expiresAt: Date().addingTimeInterval(30), subject: "test")
    }

    func refresh(_: AccountGrant) async throws -> AccountTokenResponse {
        if self.isOver { throw AccountError.reauthenticationRequired }
        return try await self.exchange(code: "", verifier: "", nonce: "")
    }

    func account(accessToken _: String) async throws -> AccountSnapshot {
        .init(schemaVersion: 1, account: .init(id: "test", displayName: "Мария Ёлкина", email: "maria@example.com"),
              identity: .init(issuer: Self.issuer.absoluteString, subject: "test"),
              organizations: [.init(id: "1", name: "Ромашка", workspaces: self.workspaces)])
    }

    func revoke(refreshToken _: String) async throws {}
    func shutdown() async {}
}

private actor AccountPageCredentials: AccountCredentialStoring {
    private var grant: AccountGrant?
    private var refuses = false

    func refuse(_ refuses: Bool) { self.refuses = refuses }
    func load() async throws -> AccountGrant? { self.grant }
    func save(_ grant: AccountGrant) async throws { self.grant = grant }

    func clear() async throws {
        if self.refuses { throw AccountError.credentialsUnavailable }
        self.grant = nil
    }
}
