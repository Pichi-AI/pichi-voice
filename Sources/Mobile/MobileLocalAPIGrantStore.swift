import Foundation
import LocalAuthentication
import Security

/// Where connected apps' access is kept. Production uses the Keychain; fixtures keep it in memory.
@MainActor
protocol MobileLocalAPIGrantStoring: AnyObject {
    func loadAll() throws -> [MobileLocalAPI.Grant]
    func save(_ grant: MobileLocalAPI.Grant) throws
    func delete(_ grant: MobileLocalAPI.Grant) throws
}

enum MobileLocalAPIGrantStoreError: Error, Equatable {
    case keychain(OSStatus)
    case invalidItem
}

/// One generic-password item per profile and app, holding the grant with only a token digest.
/// This device only, never synchronized, readable after first unlock so a locked device keeps
/// serving the recording it already admitted.
@MainActor
final class MobileLocalAPIKeychainGrantStore: MobileLocalAPIGrantStoring {
    nonisolated static var defaultNamespace: String {
        (Bundle.main.bundleIdentifier ?? AppBrand.keychainService) + ".local-api-grants.v2"
    }

    private let namespace: String

    init(namespace: String = MobileLocalAPIKeychainGrantStore.defaultNamespace) {
        self.namespace = namespace
    }

    func loadAll() throws -> [MobileLocalAPI.Grant] {
        var request = baseQuery()
        request[kSecReturnAttributes as String] = true
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitAll
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else { throw MobileLocalAPIGrantStoreError.keychain(status) }
        let items = (result as? [[String: Any]]) ?? []
        return items.compactMap { item in
            (item[kSecValueData as String] as? Data).flatMap { try? MobileLocalAPI.decoder.decode(MobileLocalAPI.Grant.self, from: $0) }
        }.sorted { $0.createdAt < $1.createdAt }
    }

    func save(_ grant: MobileLocalAPI.Grant) throws {
        let data = try MobileLocalAPI.encoder.encode(grant)
        var query = baseQuery()
        query[kSecAttrAccount as String] = grant.id
        let update: [String: Any] = [kSecValueData as String: data]
        var status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            query[kSecValueData as String] = data
            query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(query as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw MobileLocalAPIGrantStoreError.keychain(status) }
    }

    func delete(_ grant: MobileLocalAPI.Grant) throws {
        var query = baseQuery()
        query[kSecAttrAccount as String] = grant.id
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw MobileLocalAPIGrantStoreError.keychain(status)
        }
    }

    private func baseQuery() -> [String: Any] {
        let authentication = LAContext()
        authentication.interactionNotAllowed = true
        return [kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: namespace,
                kSecAttrSynchronizable as String: false,
                kSecUseAuthenticationContext as String: authentication]
    }
}

/// Fixture storage with the same replace-by-app semantics.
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
