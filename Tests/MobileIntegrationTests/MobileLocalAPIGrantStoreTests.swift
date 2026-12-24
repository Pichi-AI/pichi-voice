import Security
import XCTest
@testable import PichiVoiceMobile

/// Where the access of connected apps is kept: the simulator's own Keychain under a name of this test.
@MainActor
final class MobileLocalAPIGrantStoreTests: XCTestCase {
    private func grant(_ scheme: String, profile: String = "guest", token: String = MobileLocalAPI.makeToken(),
                       at seconds: TimeInterval = 0) -> MobileLocalAPI.Grant {
        .init(returnScheme: scheme, profileID: profile, tokenSHA256: MobileLocalAPI.tokenDigest(token),
              createdAt: Date(timeIntervalSinceReferenceDate: seconds))
    }

    func testTheKeychainKeepsOneAccessPerAppAndProfileOnThisDeviceOnly() throws {
        let namespace = "MobileLocalAPIGrantStoreTests.\(UUID())"
        let store = MobileLocalAPIKeychainGrantStore(namespace: namespace)
        addTeardownBlock { @MainActor in for grant in (try? store.loadAll()) ?? [] { try? store.delete(grant) } }
        XCTAssertEqual(try store.loadAll(), [], "nothing saved is no error")

        let first = grant("myapp", at: 1), second = grant("other", at: 2), account = grant("myapp", profile: "account", at: 3)
        do { try store.save(second) } catch MobileLocalAPIGrantStoreError.keychain(errSecMissingEntitlement) {
            throw XCTSkip("An unsigned build has no Keychain")
        }
        try store.save(first)
        try store.save(account)
        XCTAssertEqual(try store.loadAll(), [first, second, account], "oldest first")

        let renewed = grant("myapp", at: 4)
        try store.save(renewed)
        XCTAssertEqual(try MobileLocalAPIKeychainGrantStore(namespace: namespace).loadAll(), [second, account, renewed],
                       "allowed again, the app has one access, and another start of Pichi reads it")

        var found: CFTypeRef?
        let status = SecItemCopyMatching([kSecClass: kSecClassGenericPassword, kSecAttrService: namespace,
            kSecMatchLimit: kSecMatchLimitAll, kSecReturnAttributes: true, kSecAttrSynchronizable: kSecAttrSynchronizableAny] as CFDictionary, &found)
        XCTAssertEqual(status, errSecSuccess)
        let items = try XCTUnwrap(found as? [[String: Any]])
        XCTAssertEqual(items.count, 3)
        for item in items {
            XCTAssertEqual(item[kSecAttrAccessible as String] as? String, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
            XCTAssertNotEqual(item[kSecAttrSynchronizable as String] as? Bool, true)
        }

        try store.delete(renewed)
        try store.delete(renewed)
        XCTAssertEqual(try store.loadAll(), [second, account], "the same app keeps its access in another profile")
        XCTAssertEqual(try MobileLocalAPIKeychainGrantStore(namespace: namespace + ".other").loadAll(), [])
    }

    /// Access saved by an earlier build names no recordings; it is read as it is and can hold them from now on.
    func testAccessFromAnEarlierBuildIsStillRead() throws {
        let earlier = Data(#"{"createdAt":"2026-12-22T00:00:00Z","profileID":"guest","returnScheme":"myapp","tokenSHA256":"00"}"#.utf8)
        var access = try MobileLocalAPI.decoder.decode(MobileLocalAPI.Grant.self, from: earlier)
        XCTAssertNil(access.recordings)
        XCTAssertEqual(MobileLocalAPI.encode(access), earlier)
        access.recordings = [UUID(), UUID()]
        XCTAssertEqual(try MobileLocalAPI.decoder.decode(MobileLocalAPI.Grant.self, from: MobileLocalAPI.encode(access)), access)
    }

    func testAccessGivenToAnEarlierInstallationIsForgottenBeforeTheFirstSetupEnds() throws {
        let name = "MobileLocalAPIGrantStoreTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        let settings = SettingsStore(defaults: defaults)
        settings.migrateMobileSetup()
        let store = MobileLocalAPIMemoryGrantStore([grant("myapp"), grant("other", profile: "account")])

        settings.mobileSetupCompleted = true
        store.forgetEarlierInstallation(settings)
        XCTAssertEqual(store.grants.count, 2, "an ordinary launch keeps every access")
        settings.resetMobileSetupProgress()
        store.forgetEarlierInstallation(settings)
        XCTAssertEqual(store.grants.count, 2, "going through the setup once more keeps it too")

        defaults.removePersistentDomain(forName: name)
        settings.migrateMobileSetup()
        store.forgetEarlierInstallation(settings)
        XCTAssertEqual(store.grants, [])
    }
}

/// Access kept in memory, replaced by app as in the Keychain.
@MainActor
final class MobileLocalAPIMemoryGrantStore: MobileLocalAPIGrantStoring {
    private(set) var grants: [MobileLocalAPI.Grant] = []
    var failure: Error?

    init(_ grants: [MobileLocalAPI.Grant] = []) { self.grants = grants }

    func loadAll() throws -> [MobileLocalAPI.Grant] {
        if let failure { throw failure }
        return grants
    }

    func save(_ grant: MobileLocalAPI.Grant) throws {
        if let failure { throw failure }
        grants.removeAll { $0.id == grant.id }
        grants.append(grant)
    }

    func delete(_ grant: MobileLocalAPI.Grant) throws {
        if let failure { throw failure }
        grants.removeAll { $0.id == grant.id }
    }
}
