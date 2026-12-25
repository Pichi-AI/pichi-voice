import CryptoKit
import Foundation
import Security

/// Pichi Local API on iPhone and iPad. Another app on the same device starts and stops a
/// recording through `pichivoice://` links and reads its live transcript over HTTP on
/// 127.0.0.1. The user allows an app once, when it first starts a recording. Nothing here
/// depends on what the other app is: it passes what a Pichi recording has (a title, a place)
/// and one reference of its own that Pichi does not read. The contract is documented in
/// `docs/development/local-api-ios.md`.
enum MobileLocalAPI {
    nonisolated static let scheme = "pichivoice"
    nonisolated static let apiVersion = 1
    /// The first free port wins.
    #if targetEnvironment(simulator)
    // 127.0.0.1 is the Mac's own loopback here, and a simulator app can bind it next to the
    // macOS app's listener on 47733. The Mac's port stays with the Mac.
    nonisolated static let ports: [UInt16] = Array(47_734...47_740)
    #else
    nonisolated static let ports: [UInt16] = Array(47_733...47_740)
    #endif
    /// Requests here are short and need no body, so an unchecked caller can neither fill
    /// memory nor hold every connection without asking for anything.
    nonisolated static let limits = Limits(requestBytes: 16 * 1024, connections: 32, requestTime: .seconds(10))
    nonisolated static let heartbeat: Duration = .seconds(15)
    nonisolated static let longPollLimitSeconds = 25
    /// A stop link answers once the sound is saved or the text has ended, and after this long at the latest.
    nonisolated static let stopAnswerLimit: Duration = .seconds(5)
    /// A start link right after a stop waits until the last words of that recording are written down, at most this long.
    nonisolated static let startWaitLimit: Duration = .seconds(15)
    /// The server and the recording's text stay this long after `stopped`, so a client whose
    /// connection broke can still read the end.
    nonisolated static let endedRecordingGrace: Duration = .seconds(15)
    /// How many of its last recordings an app can read again with a repeated stop link.
    nonisolated static let rememberedRecordings = 50
    /// How long a start link may let its recording go on without a sign from the app.
    nonisolated static let keepAliveRange = 10...3600

    // MARK: Links

    enum Command: Equatable {
        case start(Start)
        case stop(Stop)
    }

    struct Start: Equatable {
        /// Nil on the first start: the user is asked, and the answer carries a new token.
        let token: String?
        let details: RecordingDetails
        /// Pichi ends the recording after this many seconds without a sign from the app. Nil: it waits for a stop.
        let keepAliveSeconds: Int?
        let returnURL: URL
    }

    /// What a caller may say about the recording it starts. All of it is stored with the recording.
    struct RecordingDetails: Equatable, Sendable {
        /// The recording's name in Pichi.
        var title: String?
        /// Where the recording is made, as text shown with it.
        var location: String?
        /// The caller's own reference. Pichi never interprets it and returns it only to that caller.
        var externalID: String?
    }

    struct Stop: Equatable {
        let token: String
        let sessionID: UUID?
        let returnURL: URL
    }

    /// A link Pichi will not act on. `returnURL` is set when the caller can be told why.
    struct LinkFailure: Error, Equatable {
        let reason: String
        let returnURL: URL?
    }

    /// Schemes that would hand a token to a web page or to another system service.
    private static let refusedReturnSchemes: Set<String> = [
        "file", "data", "javascript", "about", "blob", "ftp", "ws", "wss", "tel", "telprompt", "sms",
        "mailto", "webcal", "maps", "shortcuts", "workflow", "x-web-search", "app-settings", "app-prefs", "prefs", scheme,
    ]
    /// Browsers and stores also take a web address under a scheme of their own, such as
    /// `googlechromes://` or `x-safari-https://`.
    private static let refusedReturnPrefixes = [
        "itms", "facetime", "x-safari", "googlechrome", "firefox", "microsoft-edge", "brave", "opera", "yandexbrowser",
    ]

    private static func opensWebOrSystem(_ scheme: String) -> Bool {
        refusedReturnSchemes.contains(scheme) || scheme.hasSuffix("http") || scheme.hasSuffix("https")
            || refusedReturnPrefixes.contains { scheme.hasPrefix($0) }
    }

    static func parse(_ url: URL) -> Result<Command, LinkFailure> {
        guard url.scheme?.lowercased() == Self.scheme,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return .failure(.init(reason: "invalid_link", returnURL: nil))
        }
        var items: [String: String] = [:]
        for item in components.queryItems ?? [] where items[item.name] == nil {
            items[item.name] = item.value ?? ""
        }
        guard let returnURL = items["return_url"].flatMap(Self.validatedReturnURL) else {
            return .failure(.init(reason: "invalid_return_url", returnURL: nil))
        }
        let route = ([components.host ?? ""] + components.path.split(separator: "/").map(String.init))
            .filter { !$0.isEmpty }.joined(separator: "/").lowercased()
        func failure(_ reason: String) -> Result<Command, LinkFailure> {
            .failure(.init(reason: reason, returnURL: returnURL))
        }

        switch route {
        case "v1/session/start":
            // A damaged token is the same as none: the user is asked again.
            let token = items["token"].flatMap { Self.isWellFormedToken($0) ? $0 : nil }
            var details = RecordingDetails(externalID: items["external_id"].flatMap { $0.isEmpty ? nil : $0 })
            details.title = items["title"].flatMap(Self.trimmed)
            details.location = items["location"].flatMap(Self.trimmed)
            for (name, value) in [("title", details.title), ("location", details.location), ("external_id", details.externalID)] {
                if let value, !Self.isValidMetadata(value) { return failure("invalid_" + name) }
            }
            var keepAliveSeconds: Int?
            if let raw = items["keepalive_s"], !raw.isEmpty {
                guard let seconds = Self.wholeSeconds(raw), Self.keepAliveRange.contains(seconds) else {
                    return failure("invalid_keepalive_s")
                }
                keepAliveSeconds = seconds
            }
            return .success(.start(.init(token: token, details: details, keepAliveSeconds: keepAliveSeconds, returnURL: returnURL)))
        case "v1/session/stop":
            guard let token = items["token"], Self.isWellFormedToken(token) else { return failure("unauthorized") }
            var sessionID: UUID?
            if let raw = items["session_id"], !raw.isEmpty {
                guard let parsed = UUID(uuidString: raw) else { return failure("invalid_session_id") }
                sessionID = parsed
            }
            return .success(.stop(.init(token: token, sessionID: sessionID, returnURL: returnURL)))
        default:
            return failure("unknown_command")
        }
    }

    /// Text shown in Pichi; blank counts as not sent.
    private static func trimmed(_ value: String) -> String? {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// Digits only: `Int` alone would also take a sign.
    private static func wholeSeconds(_ value: String) -> Int? {
        value.allSatisfy { $0.isASCII && $0.isNumber } ? Int(value) : nil
    }

    /// `CharacterSet.controlCharacters` would also refuse the joiners inside emoji and Persian or Hindi words.
    static func isValidMetadata(_ value: String) -> Bool {
        value.count <= 200 && !value.unicodeScalars.contains { $0.properties.generalCategory == .control }
    }

    static func isWellFormedToken(_ value: String) -> Bool {
        (20...128).contains(value.utf8.count) && value.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) && $0.isASCII || "-_".unicodeScalars.contains($0)
        }
    }

    /// The only thing Pichi knows about a caller: the scheme its answers open. Access belongs to it.
    static func returnScheme(_ returnURL: URL) -> String { returnURL.scheme?.lowercased() ?? "" }

    /// Only another app's own scheme. Caller identity cannot be verified on iOS: any app may
    /// register a scheme, so the consent dialog names it and the user decides.
    static func validatedReturnURL(_ raw: String) -> URL? {
        guard raw.utf8.count <= 2048, let url = URL(string: raw), let scheme = url.scheme?.lowercased(),
              scheme.utf8.count <= 100, let first = scheme.unicodeScalars.first, CharacterSet.lowercaseLetters.contains(first), first.isASCII,
              scheme.unicodeScalars.allSatisfy({ ($0.isASCII && CharacterSet.alphanumerics.contains($0)) || "+.-".unicodeScalars.contains($0) }),
              !Self.opensWebOrSystem(scheme),
              !(Bundle.main.bundleIdentifier.map { scheme == $0.lowercased() } ?? false) else { return nil }
        return url
    }

    /// The caller's return URL with Pichi's answer added to its own query.
    static func callbackURL(_ returnURL: URL, _ answer: KeyValuePairs<String, String?>) -> URL {
        guard var components = URLComponents(url: returnURL, resolvingAgainstBaseURL: false) else { return returnURL }
        var items = components.queryItems ?? []
        for (name, value) in answer {
            guard let value else { continue }
            items.removeAll { $0.name == name }
            items.append(URLQueryItem(name: name, value: value))
        }
        components.queryItems = items
        // `+` would read as a space in most query parsers.
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return components.url ?? returnURL
    }

    // MARK: Tokens

    struct Grant: Codable, Equatable, Identifiable, Sendable {
        /// The scheme the token was sent to: it names the app to the user, and the token works
        /// only in links that return to it.
        let returnScheme: String
        /// Recordings belong to one private profile; access granted in another does not apply.
        let profileID: String
        let tokenSHA256: String
        let createdAt: Date
        /// The last recordings that this app began and has not confirmed yet: it can read them after their end as well.
        /// Nil in access saved before this was kept.
        var recordings: [UUID]? = nil

        var id: String { profileID + "/" + returnScheme }
    }

    /// 256 random bits, base64url without padding.
    static func makeToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            var generator = SystemRandomNumberGenerator()
            for index in bytes.indices { bytes[index] = UInt8.random(in: .min ... .max, using: &generator) }
        }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Only this digest is stored; the token itself exists only in the caller app.
    static func tokenDigest(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Compares digests, so the time it takes tells nothing about a secret.
    static func isSame(_ lhs: String, _ rhs: String) -> Bool {
        let left = SHA256.hash(data: Data(lhs.utf8)), right = SHA256.hash(data: Data(rhs.utf8))
        return zip(left, right).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    // MARK: Wire format

    struct Failure: Encodable {
        let error: String
        let code: String
    }

    static func failure(_ code: String, _ message: String, status: Int) -> Response {
        json(encode(Failure(error: message, code: code)), status: status)
    }

    static func json(_ body: Data, status: Int = 200) -> Response {
        Response(status: status, headers: ["Content-Type": "application/json; charset=utf-8"], body: body)
    }

    /// Times are session-relative seconds, rounded to milliseconds.
    static func seconds(_ value: TimeInterval) -> Double {
        guard value.isFinite else { return 0 }
        return (value * 1000).rounded() / 1000
    }

    /// One Server-Sent Events frame. `data` is single-line JSON.
    static func sseFrame(event: String, id: UInt64? = nil, data: Data) -> Data {
        var frame = Data()
        if let id { frame.append(Data("id: \(id)\n".utf8)) }
        frame.append(Data("event: \(event)\ndata: ".utf8))
        frame.append(data)
        frame.append(Data("\n\n".utf8))
        return frame
    }

    /// Sent before any event: a reconnect delay and a comment large enough that clients
    /// which buffer the start of a response deliver the first event at once.
    static let ssePreamble: Data = Data((":" + String(repeating: " ", count: 2048) + "\nretry: 2000\n\n").utf8)

    /// Answers, events and stored grants share one form: sorted keys and ISO 8601 dates.
    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    static func encode<T: Encodable>(_ value: T) -> Data {
        (try? encoder.encode(value)) ?? Data("{}".utf8)
    }
}
