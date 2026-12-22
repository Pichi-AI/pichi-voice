import Foundation

/// Trusted distribution settings. Runtime theme files cannot enable telemetry
/// or redirect an installed app's analytics to another destination.
nonisolated struct AnalyticsConfig: Equatable, Sendable {
    let postHogApiKey: String
    let postHogHost: String

    nonisolated static func fromBundle() -> AnalyticsConfig {
        self.from(info: Bundle.main.infoDictionary ?? [:])
    }

    nonisolated static func from(info: [String: Any]) -> AnalyticsConfig {
        let disabled = AnalyticsConfig(postHogApiKey: "", postHogHost: "")
        let enabled = (info["PICHI_POSTHOG_ENABLED"] as? String)?.lowercased() == "yes"
        guard enabled,
              let key = info["PICHI_POSTHOG_PROJECT_TOKEN"] as? String,
              self.isProjectToken(key),
              let host = info["PICHI_POSTHOG_HOST"] as? String,
              self.validatedHost(host) != nil
        else { return disabled }
        return AnalyticsConfig(postHogApiKey: key, postHogHost: host)
    }

    nonisolated var isConfigured: Bool {
        Self.isProjectToken(self.postHogApiKey) && Self.validatedHost(self.postHogHost) != nil
    }

    nonisolated var batchURL: URL? {
        guard self.isConfigured, let host = Self.validatedHost(self.postHogHost) else { return nil }
        return host.appendingPathComponent("batch")
    }

    private nonisolated static func isProjectToken(_ value: String) -> Bool {
        // Never package a personal/admin API token (phx_*) or unresolved build variable.
        value.hasPrefix("phc_") && (8...256).contains(value.count)
            && value.utf8.allSatisfy { byte in
                (65...90).contains(byte) || (97...122).contains(byte)
                    || (48...57).contains(byte) || byte == 95 || byte == 45
            }
    }

    fileprivate nonisolated static func validatedHost(_ value: String) -> URL? {
        guard let components = URLComponents(string: value), components.scheme == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              components.path.isEmpty || components.path == "/",
              components.port == nil || components.port == 443
        else { return nil }
        // The host comes from the distributor's trusted build config, including
        // a self-hosted HTTPS instance. No cloud region or upstream token fallback.
        return components.url
    }
}

/// Write-only destination of approved meeting log lines. It works only next to configured
/// analytics, so the privacy panel and the detailed analytics switch always cover it.
nonisolated struct AnalyticsLogConfig: Equatable, Sendable {
    let host: String
    let user: String
    let token: String

    static func fromBundle() -> AnalyticsLogConfig {
        self.from(info: Bundle.main.infoDictionary ?? [:])
    }

    static func from(info: [String: Any]) -> AnalyticsLogConfig {
        guard AnalyticsConfig.from(info: info).isConfigured else { return AnalyticsLogConfig(host: "", user: "", token: "") }
        return AnalyticsLogConfig(
            host: info["PICHI_GRAFANA_LOKI_URL"] as? String ?? "",
            user: info["PICHI_GRAFANA_LOKI_USER"] as? String ?? "",
            token: info["PICHI_GRAFANA_LOKI_TOKEN"] as? String ?? ""
        )
    }

    var isConfigured: Bool {
        AnalyticsConfig.validatedHost(self.host) != nil
            && (1...32).contains(self.user.count) && self.user.utf8.allSatisfy { (48...57).contains($0) }
            && self.token.hasPrefix("glc_") && (8...1024).contains(self.token.count)
            && self.token.utf8.allSatisfy { byte in
                (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte)
                    || [43, 45, 47, 61, 95].contains(byte)
            }
    }

    var pushURL: URL? {
        guard self.isConfigured else { return nil }
        return AnalyticsConfig.validatedHost(self.host)?.appendingPathComponent("loki/api/v1/push")
    }

    var authorization: String { "Basic " + Data("\(self.user):\(self.token)".utf8).base64EncodedString() }
}
