#if os(macOS)
import CryptoKit
import Foundation
import LocalAuthentication
import Security

nonisolated enum DirectCalendarProvider: String, Codable, CaseIterable, Sendable {
    case google, outlook, yandex

    var title: String {
        switch self {
        case .google: "Google Calendar"
        case .outlook: "Outlook"
        case .yandex: "Yandex Calendar"
        }
    }

    var scopes: [String] {
        switch self {
        case .google:
            ["https://www.googleapis.com/auth/calendar.calendarlist.readonly", "https://www.googleapis.com/auth/calendar.events.readonly"]
        case .outlook:
            ["https://graph.microsoft.com/Calendars.Read", "offline_access"]
        case .yandex:
            ["calendar:calendars.read", "calendar:events.read"]
        }
    }

    var permissionsPage: String {
        switch self {
        case .google: "https://myaccount.google.com/connections"
        case .outlook: "https://myapplications.microsoft.com/"
        case .yandex: "https://id.yandex.ru/personal/data-access"
        }
    }

    var authorize: String {
        switch self {
        case .google: "https://accounts.google.com/o/oauth2/v2/auth"
        case .outlook: "https://login.microsoftonline.com/common/oauth2/v2.0/authorize"
        case .yandex: "https://oauth.yandex.ru/authorize"
        }
    }

    var tokenEndpoint: String {
        switch self {
        case .google: "https://oauth2.googleapis.com/token"
        case .outlook: "https://login.microsoftonline.com/common/oauth2/v2.0/token"
        case .yandex: "https://oauth.yandex.ru/token"
        }
    }
}

/// Public native clients only. Neither an imported theme nor a URL from an invitation can set endpoints.
nonisolated struct DirectCalendarClient: Sendable, Equatable {
    let provider: DirectCalendarProvider
    let clientID: String
    let redirect: URL

    static func configured(in bundle: Bundle = .main) -> [DirectCalendarProvider: Self] {
        self.configured(info: bundle.infoDictionary ?? [:])
    }

    static func configured(info: [String: Any]) -> [DirectCalendarProvider: Self] {
        guard let bundle = info["CFBundleIdentifier"] as? String,
              bundle.range(of: #"^[a-zA-Z][a-zA-Z0-9.-]+$"#, options: .regularExpression) != nil,
              let types = info["CFBundleURLTypes"] as? [[String: Any]] else { return [:] }
        let registered = Set(types.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] })
        var clients = [DirectCalendarProvider: Self]()
        for provider in DirectCalendarProvider.allCases {
            guard let id = info["PichiCalendar." + provider.rawValue] as? String,
                  !id.isEmpty, id.utf8.count <= 200, !id.contains(where: \.isWhitespace) else { continue }
            let callback: String
            switch provider {
            case .google:
                guard id.range(of: #"^[0-9]+-[a-z0-9]+\.apps\.googleusercontent\.com$"#, options: .regularExpression) != nil else { continue }
                callback = id.split(separator: ".").reversed().joined(separator: ".") + ":/oauth2redirect"
            case .outlook:
                guard let uuid = UUID(uuidString: id), uuid.uuidString != "00000000-0000-0000-0000-000000000000" else { continue }
                callback = "msauth." + bundle + "://auth"
            case .yandex:
                guard id.range(of: #"^[a-f0-9]{32}$"#, options: .regularExpression) != nil else { continue }
                callback = bundle + "://calendar-yandex"
            }
            guard let url = URL(string: callback), let scheme = url.scheme, registered.contains(scheme) else { continue }
            clients[provider] = Self(provider: provider, clientID: id, redirect: url)
        }
        return clients
    }

    @MainActor
    func signIn(using browser: any AccountBrowserAuthenticating, http: any AccountHTTPRequesting) async throws -> DirectCalendarGrant {
        let attempt = try AccountAuthorizationAttempt(redirectURI: self.redirect)
        var request = URLComponents(string: self.provider.authorize)
        var fields = [
            "response_type": "code", "client_id": self.clientID, "redirect_uri": self.redirect.absoluteString,
            "scope": self.provider.scopes.joined(separator: " "), "state": attempt.state,
            "code_challenge": attempt.challenge, "code_challenge_method": "S256",
        ]
        switch self.provider {
        case .google:
            fields["access_type"] = "offline"
            fields["prompt"] = "consent select_account"
        case .outlook: fields["prompt"] = "select_account"
        case .yandex: fields["force_confirm"] = "yes"
        }
        request?.queryItems = fields.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = request?.url, let scheme = self.redirect.scheme else { throw AccountError.invalidConfiguration }
        try Task.checkCancellation()
        let callback = try await browser.authenticate(url: url, callbackScheme: scheme, requiresExplicitIdentity: true)
        try Task.checkCancellation()
        return try await self.exchange([
            "grant_type": "authorization_code", "code": try attempt.code(from: callback),
            "redirect_uri": self.redirect.absoluteString, "code_verifier": attempt.verifier,
        ], http: http)
    }

    func refresh(_ grant: DirectCalendarGrant, http: any AccountHTTPRequesting) async throws -> DirectCalendarGrant {
        // Yandex requires a client secret to refresh. A public native client must ask again instead.
        guard self.provider != .yandex, let refresh = grant.refresh, !refresh.isEmpty else { throw AccountError.reauthenticationRequired }
        return try await self.exchange(["grant_type": "refresh_token", "refresh_token": refresh], http: http)
    }

    private struct Tokens: Decodable {
        let access_token: String
        let token_type: String
        let refresh_token: String?
        let expires_in: Double
        let scope: String?
    }

    private func exchange(_ fields: [String: String], http: any AccountHTTPRequesting) async throws -> DirectCalendarGrant {
        guard let url = URL(string: self.provider.tokenEndpoint) else { throw AccountError.invalidConfiguration }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var parameters = fields
        parameters["client_id"] = self.clientID
        let safe = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        request.httpBody = Data(parameters.map { key, value in
            key + "=" + (value.addingPercentEncoding(withAllowedCharacters: safe) ?? "")
        }.joined(separator: "&").utf8)
        let reply = try JSONDecoder().decode(Tokens.self, from: await http.request(request))
        guard reply.token_type.lowercased() == "bearer", reply.expires_in > 0,
              !reply.access_token.isEmpty, reply.access_token.utf8.allSatisfy({ (33...126).contains($0) }) else { throw AccountError.invalidToken }
        if let scope = reply.scope {
            let granted = Set(scope.split(separator: " ").map(String.init))
            let expected = self.provider.scopes.filter { $0 != "offline_access" }
            guard expected.allSatisfy({ granted.contains($0) || (self.provider == .outlook && granted.contains("Calendars.Read")) }) else {
                throw AccountError.permissionDenied
            }
        }
        return DirectCalendarGrant(
            clientID: self.clientID,
            access: reply.access_token,
            refresh: self.provider == .yandex ? nil : reply.refresh_token ?? fields["refresh_token"],
            expires: Date().addingTimeInterval(reply.expires_in)
        )
    }
}

nonisolated struct DirectCalendarGrant: Codable, Sendable {
    let clientID: String
    let access: String
    let refresh: String?
    let expires: Date
}

nonisolated protocol DirectCalendarCredentials: Sendable {
    func read() throws -> DirectCalendarGrant
    func write(_ grant: DirectCalendarGrant) throws
    func remove() throws
}

/// Called only on the account's reader actor. One device-only item per profile and connection.
/// Keep calendar credentials separate from the Pichi sign-in and model-provider key stores.
nonisolated struct DirectCalendarKeychain: DirectCalendarCredentials {
    let service: String
    let account: UUID

    private var query: [String: Any] {
        let context = LAContext()
        context.interactionNotAllowed = true
        return [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: self.service + ".direct-calendars.v1",
            kSecAttrAccount as String: self.account.uuidString, kSecAttrSynchronizable as String: false,
            kSecUseAuthenticationContext as String: context,
        ]
    }

    func read() throws -> DirectCalendarGrant {
        guard let data = try self.data() else { throw AccountError.credentialsUnavailable }
        return try JSONDecoder().decode(DirectCalendarGrant.self, from: data)
    }

    private func data() throws -> Data? {
        var request = self.query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let bytes = result as? Data, bytes.count <= 131_072 else { throw AccountError.credentialsUnavailable }
        return bytes
    }

    func write(_ grant: DirectCalendarGrant) throws {
        let data = try JSONEncoder().encode(grant)
        guard data.count <= 131_072 else { throw AccountError.credentialsUnavailable }
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        let status = SecItemUpdate(self.query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            let insert = self.query.merging(attributes) { _, value in value }
            guard SecItemAdd(insert as CFDictionary, nil) == errSecSuccess else { throw AccountError.credentialsUnavailable }
        } else if status != errSecSuccess { throw AccountError.credentialsUnavailable }
        guard try self.data() == data else { throw AccountError.credentialsUnavailable }
    }

    func remove() throws {
        let status = SecItemDelete(self.query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound, try self.data() == nil else { throw AccountError.credentialsUnavailable }
    }
}
#endif
