import Foundation

/// The part of a local log message that may leave this Mac. Only listed messages match, and only
/// their listed fields are kept, so new wording stays local until it is reviewed here.
nonisolated struct MeetingLogLine: Equatable, Sendable {
    let text: String
    let isFailure: Bool

    init?(
        _ message: String,
        registered: Set<String>? = nil,
        callApp: (String) -> String = MeetingLogLine.callApp(bundleIdentifier:)
    ) {
        let tokens = message.split(whereSeparator: \.isWhitespace).map(String.init)
        let phrase = tokens.prefix { !$0.contains("=") }.joined(separator: " ")
        guard let allowedKeys = Self.allowedKeys[phrase] else { return nil }

        var values: [String: String] = [:]
        for token in tokens.drop(while: { !$0.contains("=") }) {
            guard let separator = token.firstIndex(of: "=") else { continue }
            let key = String(token[..<separator])
            guard allowedKeys.contains(key), values[key] == nil else { continue }
            values[key] = String(token[token.index(after: separator)...])
        }

        var fields = ["event=" + Self.eventName(phrase)]
        let model = AnalyticsModelDescriptor(provider: values["provider"] ?? "", model: values["model"] ?? "")
        for key in allowedKeys {
            guard let value = values[key] else { continue }
            switch key {
            case "errorCode", "underlyingCode":
                let code = AnalyticsErrorCode(diagnosticCode: value)
                let prefix = key == "errorCode" ? "error" : "underlying"
                fields.append("\(prefix)_domain=\(code.domain) \(prefix)_code=\(code.code)")
            case "session":
                guard UUID(uuidString: value) != nil else { continue }
                fields.append("session=\(value.prefix(8).lowercased())")
            case "bundle":
                fields.append("call_app=\(callApp(value))")
            case "module":
                let modules = registered ?? AnalyticsMeetingApp.registeredModuleIDs
                fields.append("module=\(value == "none" ? value : AnalyticsMeetingApp.reported(value, registered: modules))")
            case "provider":
                fields.append("provider=\(model.provider)")
            case "model":
                fields.append("model=\(model.model)")
            case "appVersion", "build":
                fields.append("crashed_\(key == "build" ? "build" : "app_version")=\(Self.token(value, allowing: "._-+"))")
            default:
                fields.append("\(key)=\(Self.token(value, allowing: "_-"))")
            }
        }
        self.text = fields.joined(separator: " ")
        self.isFailure = values["outcome"] == "failed" || values["errorCode"] != nil || phrase == Self.crashPhrase
    }

    /// Native call apps are named by their module. Any other bundle identifier could name an
    /// app the person uses, so it is reduced to a kind.
    static func callApp(bundleIdentifier: String) -> String {
        if let module = MeetingCommunicationModuleHost.nativeModuleID(bundleIdentifier: bundleIdentifier) { return module }
        return MeetingAppRegistry.isBrowserApp(bundleIdentifier: bundleIdentifier) ? "browser" : "other"
    }

    private static let crashPhrase = "Crash report received"

    private static let allowedKeys: [String: [String]] = [
        "Meeting start": ["outcome", "mode", "recordAgain", "errorCode"],
        "Meeting start speech_deferred": ["stage", "errorCode"],
        "Meeting start_configuration": ["outcome", "source", "mode", "scope", "requirePreferred", "errorCode"],
        "Meeting source_applications": ["outcome", "errorCode"],
        "Meeting start_prompt": ["outcome", "reason"],
        "Meeting stop": ["outcome", "errorCode"],
        "Meeting unexpected_stop": ["outcome", "session", "errorCode"],
        "Meeting retry": ["outcome", "session", "restarting", "languageChange", "errorCode"],
        "Meeting save": ["outcome", "context", "session", "errorCode"],
        "Meeting microphone_toggle": ["outcome", "errorCode"],
        "Meeting processing": ["outcome", "session", "stage", "elapsedMs", "handbackMs", "errorCode"],
        "Meeting processing restarted": ["session", "reason"],
        "Meeting stop_to_ready": ["session", "mode", "tracks", "elapsedMs", "transcriptComplete"],
        "Meeting capture_event": ["kind", "track", "state"],
        "Meeting track_health": ["track", "status", "silenceWatchdog"],
        "Meeting capture_method": ["track", "method"],
        "Meeting echo_protection": ["state"],
        "Meeting live transcript coverage incomplete": ["reason"],
        "Meeting microphone_mute": ["state"],
        "Meeting mute_observation": ["enabled", "reason", "scope", "accessibilityTrusted"],
        "Meeting mute_observation bound": ["module", "method"],
        "Meeting mute_observation summary": ["bound", "module", "polls", "oneCall", "severalCalls", "probeFailures"],
        "Meeting recovery_scan": ["recoverable", "viable"],
        "Meeting summary": [
            "outcome", "kind", "route", "provider", "model", "session", "errorCode", "httpStatus", "underlyingCode",
        ],
        Self.crashPhrase: ["exceptionType", "signal", "objcException", "appVersion", "build"],
        "confirm-rejected": ["reason", "bundle"],
        "prompt-shown": ["bundle"],
        "prompt-suppressed": ["reason", "bundle"],
        "prompt-dont-show-again": [],
        "episode-ended": ["bundle"],
        "end-of-meeting-watch": ["state", "bundle"],
        "end-of-meeting-watch-started": ["path", "bundle"],
        "end-of-meeting-watch-followed": ["bundle"],
        "end-of-meeting-watch-not-attached": ["reason"],
        "end-of-meeting-watch-stopped": ["reason", "bundle"],
        "end-of-meeting-asked": [],
        "end-of-meeting-withdrawn": [],
        "end-of-meeting-prompt-shown": [],
        "end-of-meeting-prompt-hidden": [],
    ]

    private static func eventName(_ phrase: String) -> String {
        (phrase.hasPrefix("Meeting ") ? String(phrase.dropFirst("Meeting ".count)) : phrase)
            .lowercased()
            .replacingOccurrences(of: " ", with: "_")
    }

    private static func token(_ value: String, allowing punctuation: String) -> String {
        let isToken = (1...64).contains(value.count) && value.unicodeScalars.allSatisfy {
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || punctuation.unicodeScalars.contains($0))
        }
        return isToken ? value : "other"
    }
}
