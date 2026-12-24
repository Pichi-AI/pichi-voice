@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Pichi: the cleanup styles (FluidVoice 1.6.14) belong to the private profile that chose them, like every other
/// setting. One profile neither sees nor changes the styles of another, and each is offered the default apps once.
@MainActor
final class CleanupModesProfileTests: XCTestCase {
    private static let mail = "com.apple.mail"
    private let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("CleanupModesProfile-\(UUID().uuidString)", isDirectory: true)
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
        let identity = AccountIdentity(issuer: "https://synthetic.invalid/styles", subject: name + self.root.lastPathComponent, internalUserID: name)
        let context = AccountContext(identity: identity, organizationID: "organization", workspaceID: "workspace", generation: UUID())
        let profile = try PrivateProfileStorage.proposed(context: context, generation: UUID(), legacyRootDirectory: self.root)
        self.domains.insert(AppBrand.storageNamespace + ".private-profile." + profile.id)
        PrivateProfileStorage.select(profile)
    }

    private func mode(_ id: String) throws -> CleanupMode {
        try XCTUnwrap(SettingsStore.shared.cleanupModes.first { $0.id == id })
    }

    /// What the device keeps outside every account.
    private var deviceValues: [NSObject?] {
        [SettingsStore.cleanupModesKey, SettingsStore.cleanupModeSeededAppsKey, SettingsStore.cleanupModeSeededWebsitesKey]
            .map { UserDefaults.standard.object(forKey: $0) as? NSObject }
    }

    func testEachProfileKeepsItsOwnStylesAppsAndWebsites() throws {
        let device = self.deviceValues
        let settings = SettingsStore.shared
        try self.select("first")
        settings.setDictationTextStyle(.veryCasual, forMode: "work")
        settings.moveApp(.init(bundleID: "com.example.synthetic", name: "Synthetic"), toMode: "personal")
        settings.addInstalledDefaultApps(installed: [Self.mail])
        settings.removeAppFromCleanupModes(Self.mail)
        settings.moveWebsite("example.com", toMode: "work")

        try self.select("second")
        XCTAssertEqual(try self.mode("work").style, .formal, "Another profile starts with its own styles")
        XCTAssertTrue(settings.cleanupModes.allSatisfy { $0.apps.isEmpty && $0.websites.isEmpty })
        settings.addInstalledDefaultApps(installed: [Self.mail])
        XCTAssertEqual(try self.mode("email").apps.map(\.bundleID), [Self.mail], "The other profile's removal is not its own")
        settings.setCleanupLevel(.none, forMode: "work")

        try self.select("first")
        XCTAssertEqual(try self.mode("work").style, .veryCasual)
        XCTAssertNotEqual(try self.mode("work").level, .none)
        XCTAssertEqual(try self.mode("work").websites, ["example.com"])
        XCTAssertEqual(try self.mode("personal").apps.map(\.bundleID), ["com.example.synthetic"])
        settings.addInstalledDefaultApps(installed: [Self.mail])
        XCTAssertEqual(try self.mode("email").apps, [], "An app removed once is not offered again after a restart")
        XCTAssertEqual(self.deviceValues, device, "An account writes nothing outside its own settings")
    }

    func testAProfileThatOpensIsOfferedTheDefaultWebsites() async throws {
        try self.select("opened")
        let opened = PrivateProfileStorage.current
        await SettingsStore.placeDefaultCleanupTargets(in: opened).value
        let expected = CleanupMode.defaultWebsites.filter { $0.kind == .work }.map(\.site)
        XCTAssertEqual(try self.mode("work").websites, expected)

        // The list of installed apps was read for a profile that has closed since.
        try self.select("next")
        await SettingsStore.placeDefaultCleanupTargets(in: opened).value
        XCTAssertTrue(SettingsStore.shared.cleanupModes.allSatisfy { $0.apps.isEmpty && $0.websites.isEmpty })
    }

    func testAHiddenProfileTakesNoDefaults() async throws {
        try self.select("hidden")
        PrivateProfileStorage.conceal(generation: UUID())
        await SettingsStore.placeDefaultCleanupTargets(in: PrivateProfileStorage.current).value
        try self.select("hidden")
        XCTAssertTrue(SettingsStore.shared.cleanupModes.allSatisfy { $0.apps.isEmpty && $0.websites.isEmpty })
    }
}
