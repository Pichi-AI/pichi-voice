import Foundation
import XCTest
@testable import PichiVoiceMobile

/// The switch, its question and the real publication service over a disposable account store.
/// The server is synthetic: no network, Keychain, microphone or model is used.
@MainActor
final class MobileCloudSharingConsentTests: XCTestCase {
    private var root: URL!
    private var previous: PrivateProfileSnapshot!
    private var wasAdmitted = false
    private let configuration = LegacyAccountConfiguration(apiBaseURL: URL(string: "https://sharing.example")!,
        bundleIdentifier: "ai.synthetic.voice")
    private var transport: SharingTransport!
    private var profiles: PrivateProfileService!
    private var meetings: PrivateProfileMeetingStore!
    private var account: AccountSessionService!
    private var service: PichiCloudPublicationService!
    private var interaction: MobileCloudInteraction!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("sharing-consent-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        previous = PrivateProfileStorage.current; wasAdmitted = PrivateProfileStorage.acceptsNewWork
        PrivateProfileStorage.select(try PrivateProfileStorage.proposed(context: nil, generation: UUID(), legacyRootDirectory: root))
        profiles = PrivateProfileService(); meetings = PrivateProfileMeetingStore()
        try profiles.configure(isBusy: { false }, prepare: { [meetings] in await meetings!.finishProfileTransition() }, activate: { _ in })
        transport = SharingTransport(configuration: configuration)
        account = AccountSessionService(configuration: nil, browser: SharingBrowser(), transport: SharingOIDC(),
            credentials: SharingCredentials(), lifecycle: profiles, legacyConfiguration: configuration, legacyTransport: transport)
        service = PichiCloudPublicationService(account: account, meetings: meetings, profiles: profiles, savesDraftsOnly: true,
            requiredSharingDisclosure: MobileCloudSharingDisclosure.version,
            recordingCipher: { try MeetingRecordingCipher(profileID: $0.id, key: Data(repeating: 0x52, count: 32)) })
        try await service.install()
        await account.signIn(email: "synthetic@example.invalid", password: "synthetic-only")
        try await account.selectWorkspace(organizationID: "17", workspaceID: "9")
        try await service.refresh()
        interaction = MobileCloudInteraction(session: account, profiles: profiles)
    }

    override func tearDown() async throws {
        try await interaction?.prepareForPrivateProfileTransition()
        await service?.shutdown(); await account?.shutdown(); await meetings?.finishProfileTransition()
        interaction = nil; service = nil; account = nil; meetings = nil; profiles = nil; transport = nil
        if let previous { PrivateProfileStorage.select(previous); if !wasAdmitted { PrivateProfileStorage.closeAdmission() } }
        if let root { try FileManager.default.removeItem(at: root) }
    }

    private func finishCommand() async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while interaction.action != nil {
            guard ContinuousClock.now < deadline else { return XCTFail("The sharing command did not finish") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func deliver(_ enabled: Bool, _ acceptedDisclosure: Int?) {
        interaction.run(.toggle(enabled)) { [service] _ in
            try await service!.setCloudSyncEnabled(enabled, acceptedDisclosure: acceptedDisclosure)
        }
    }

    private func newRecordingsAreSent() async throws -> Bool { try await service.prepareAutomaticCapture() }

    func testOnlyAnExplicitAgreementTurnsSendingOn() async throws {
        let request = MobileCloudSharingRequest()
        request.agree(deliver: deliver)
        XCTAssertNil(interaction.action, "An answer without a question does nothing")

        request.setEnabled(true, service: service, deliver: deliver)
        XCTAssertTrue(request.isAsking)
        XCTAssertNil(interaction.action, "The switch alone starts no command")
        request.isAsking = false // Not now, or the sheet is swiped away.
        try await service.refresh()
        XCTAssertFalse(service.snapshot.cloudSyncEnabled)
        var sends = try await newRecordingsAreSent()
        XCTAssertFalse(sends)

        request.setEnabled(true, service: service, deliver: deliver)
        request.agree(deliver: deliver)
        XCTAssertFalse(request.isAsking)
        try await finishCommand()
        XCTAssertFalse(interaction.failed)
        XCTAssertTrue(service.snapshot.cloudSyncEnabled)
        sends = try await newRecordingsAreSent()
        XCTAssertTrue(sends)

        request.setEnabled(false, service: service, deliver: deliver)
        XCTAssertFalse(request.isAsking, "Turning sending off needs no agreement")
        try await finishCommand()
        XCTAssertFalse(service.snapshot.cloudSyncEnabled)
        request.setEnabled(true, service: service, deliver: deliver)
        XCTAssertTrue(request.isAsking, "Turning it on again asks again")
        let requests = await transport.performed
        XCTAssertEqual(requests, 0, "Changing this setting sends no recording")
    }

    func testASettingFromAnEarlierVersionStaysOffUntilItIsReviewed() async throws {
        let directory = PrivateProfileStorage.current.directory("CloudPublication").appendingPathComponent("Consent", isDirectory: true)
        try await PichiPublicationConsentStore(directory: directory, destination: .legacy(configuration))
            .setCloudSyncEnabled(true, for: XCTUnwrap(account.context))
        try await service.refresh()
        XCTAssertFalse(service.snapshot.cloudSyncEnabled)
        XCTAssertTrue(service.snapshot.needsSharingReview)
        let sends = try await newRecordingsAreSent()
        XCTAssertFalse(sends)

        let request = MobileCloudSharingRequest()
        request.setEnabled(true, service: service, deliver: deliver)
        request.agree(deliver: deliver)
        try await finishCommand()
        XCTAssertTrue(service.snapshot.cloudSyncEnabled)
        XCTAssertFalse(service.snapshot.needsSharingReview)
    }

    func testTheServiceRefusesToBeTurnedOnPastTheQuestion() async throws {
        do { try await service.setCloudSyncEnabled(true); XCTFail("No code path can skip the disclosure") }
        catch { XCTAssertEqual(error as? PichiCloudPublicationControlFailure, .sharingDisclosureRequired) }
        XCTAssertFalse(service.snapshot.cloudSyncEnabled)
    }

    func testTheDisclosureNamesDataRecipientAndProvidersInBothLanguages() throws {
        for language in [PichiInterfaceLanguage.english, .russian] {
            func text(_ key: String) -> String { AppLocalization.text("cloud.sharing." + key, language: language, bundle: .main) }
            for topic in MobileCloudSharingDisclosure.Topic.allCases {
                for part in ["title", "body"] {
                    let key = topic.rawValue + "." + part
                    XCTAssertNotEqual(text(key), "cloud.sharing." + key, "Missing \(language) copy")
                }
            }
            for provider in ["Anthropic", "OpenAI", "Google", "Alibaba Cloud", "Yandex Cloud"] {
                XCTAssertTrue(text("ai.body").contains(provider))
            }
            XCTAssertTrue(text("recipient.body").contains("%@") && text("recipient.body").contains("Aspirity Inc"))
            for key in ["title", "intro", "agree", "providers", "reviewNeeded"] {
                XCTAssertNotEqual(text(key), "cloud.sharing." + key, "Missing \(language) copy")
            }
        }
        XCTAssertTrue(MobileCloudSharingDisclosure.Topic.recipient.body(host: "app.example").contains("(app.example)"))
        XCTAssertNotNil(AppBrand.privacyPolicyURL)
        XCTAssertNotNil(AppBrand.aiProvidersURL)
    }
}

@MainActor private final class SharingBrowser: AccountBrowserAuthenticating {
    func authenticate(url: URL, callbackScheme: String) async throws -> URL { throw AccountError.unconfigured }
    func cancel() {}
}
private actor SharingCredentials: AccountCredentialStoring {
    func load() async throws -> AccountGrant? { nil }
    func save(_ grant: AccountGrant) async throws { throw AccountError.invalidState }
    func clear() async throws {}
}
private actor SharingOIDC: AccountTransporting {
    func authorizationURL(state: String, nonce: String, challenge: String) async throws -> URL { throw AccountError.unconfigured }
    func exchange(code: String, verifier: String, nonce: String) async throws -> AccountTokenResponse { throw AccountError.unconfigured }
    func refresh(_ grant: AccountGrant) async throws -> AccountTokenResponse { throw AccountError.unconfigured }
    func account(accessToken: String) async throws -> AccountSnapshot { throw AccountError.unconfigured }
    func revoke(refreshToken: String) async throws {}
}
private actor SharingTransport: LegacyAccountTransporting {
    let configuration: LegacyAccountConfiguration
    private(set) var performed = 0
    init(configuration: LegacyAccountConfiguration) { self.configuration = configuration }
    func login(email: String, password: String, captchaToken: String?) async throws -> AccountSnapshot { try await account() }
    func account() async throws -> AccountSnapshot {
        .init(schemaVersion: 1, account: .init(id: "123", displayName: "Synthetic account", email: "synthetic@example.invalid"),
            identity: .init(issuer: "", subject: "", legacyOrigin: configuration.apiBaseURL.absoluteString),
            organizations: [.init(id: "17", name: "Synthetic organization",
                workspaces: [.init(id: "9", name: "Synthetic workspace", capabilities: ["recordings:import"])])], activeOrganizationID: "17")
    }
    func switchOrganization(_ organizationID: String) async throws -> AccountSnapshot { try await account() }
    func perform(_ request: URLRequest) async throws -> LegacyAccountHTTPResponse { performed += 1; throw AccountError.invalidConfiguration }
    func logout() async throws {}
    func clearSession() async {}
    func shutdown() async {}
}
