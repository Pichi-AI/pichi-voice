import Foundation
#if os(macOS) && !PICHI_MEETING_MODELS_STANDALONE
import PichiCallObservation
#endif

nonisolated enum MeetingCallService: String, Codable {
    case googleMeet, zoom, teams, webex, yandexTelemost, konturTalk, mtsLink

    init?(applicationBundleIdentifier: String) {
        switch applicationBundleIdentifier {
        case "us.zoom.xos": self = .zoom
        case "com.microsoft.teams2", "com.microsoft.teams": self = .teams
        case "com.cisco.webexmeetingsapp", "Cisco-Systems.Spark": self = .webex
        default: return nil
        }
    }
}

/// One call, as named by a calendar invite or by the call FluidVoice recorded.
nonisolated struct MeetingCallLink: Codable, Hashable {
    var service: MeetingCallService
    /// The room on that service, such as a Meet code or Zoom meeting number. Nil when only the service is known.
    var room: String?

    init(service: MeetingCallService, room: String? = nil) {
        self.service = service
        self.room = room
    }

    /// `path` is percent-decoded, as `URL.path` and `URLComponents.path` return it.
    init?(host: String, path: String) {
        let host = host.lowercased()
        // The live tab and the invitation must use the same room identity.
        // The original reader may also report a service without a known room.
        if let room = Self.invitedRoom(host: host, path: path) {
            self = room
            return
        }
        let segments = path.split(separator: "/").map(String.init)
        if host == "meet.google.com" {
            self.init(service: .googleMeet, room: Self.meetCode(segments))
        } else if host == "zoom.us" || host.hasSuffix(".zoom.us") {
            self.init(service: .zoom, room: Self.zoomMeetingNumber(segments))
        } else if host == "teams.microsoft.com" || host == "teams.live.com" {
            self.init(service: .teams, room: Self.teamsRoom(segments))
        } else if host == "webex.com" || host.hasSuffix(".webex.com") {
            self.init(service: .webex)
        } else {
            return nil
        }
    }

    static func links(in text: String) -> [MeetingCallLink] {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        var links: [MeetingCallLink] = []
        for match in detector.matches(in: text, range: range) {
            guard let url = match.url, let host = url.host,
                  let link = MeetingCallLink(host: host, path: url.path),
                  !links.contains(link)
            else { continue }
            links.append(link)
        }
        return links
    }

    private static func meetCode(_ segments: [String]) -> String? {
        let code = (segments.first == "meet" ? segments.dropFirst().first : segments.first)?.lowercased()
        guard let code, code.split(separator: "-").map(\.count) == [3, 4, 3] else { return nil }
        return code
    }

    /// `/j/123`, `/s/123`, `/wc/123/join` and `/wc/join/123` all name meeting 123.
    private static func zoomMeetingNumber(_ segments: [String]) -> String? {
        guard let first = segments.first, ["j", "s", "wc"].contains(first) else { return nil }
        return segments.dropFirst().prefix(2).first { !$0.isEmpty && $0.allSatisfy(\.isASCIIDigit) }
    }

    /// Classic links carry the meeting thread (`/l/meetup-join/19:meeting_…@thread.v2/0`); newer ones `/meet/<id>`.
    private static func teamsRoom(_ segments: [String]) -> String? {
        if let index = segments.firstIndex(of: "meetup-join"), index + 1 < segments.count {
            return segments[index + 1].lowercased()
        }
        if let index = segments.firstIndex(of: "meet"), index + 1 < segments.count {
            return segments[index + 1].lowercased()
        }
        return nil
    }
}

// Pichi: a service or an ordinary calendar entry is not an invitation to a call.
// Never open a URL, unwrap a redirect or retain a query, fragment or password.
nonisolated extension MeetingCallLink {
    static func invitationLink(_ url: URL) -> MeetingCallLink? {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "https", parts.user == nil, parts.password == nil,
              parts.port == nil || parts.port == 443,
              let host = parts.host?.lowercased(), parts.percentEncodedHost?.lowercased() == host,
              !parts.percentEncodedPath.lowercased().contains("%2f") else { return nil }
        return self.invitedRoom(host: host, path: parts.path)
    }

    /// An HTML anchor contributes only its actual target. Consume an entire bare URL
    /// so an unrelated link containing a second URL cannot donate a meeting.
    static func invitationLinks(in text: String) -> [MeetingCallLink] {
        guard text.localizedCaseInsensitiveContains("https://"), let detector = self.inviteTokens else { return [] }
        var links: [MeetingCallLink] = []
        detector.enumerateMatches(in: text, range: NSRange(text.startIndex..., in: text)) { match, _, stop in
            guard let match else { return }
            var address: Substring
            if match.range(at: 1).location != NSNotFound {
                guard let href = self.href?.firstMatch(in: text, range: match.range(at: 1)),
                      let range = Range(href.range(at: 1), in: text) else { return }
                address = text[range]
            } else if let range = Range(match.range(at: 2), in: text) {
                address = text[range]
                while let last = address.last, ".,!?:;)]}»".contains(last) { address.removeLast() }
            } else { return }
            guard let url = URL(string: String(address)), let link = self.invitationLink(url),
                  !links.contains(link) else { return }
            links.append(link)
            if links.count == 16 { stop.pointee = true }
        }
        return links
    }

    private static let inviteTokens = try? NSRegularExpression(
        pattern: #"(?is)<!--.*?-->|<a(\s[^>]*)>(?:.*?</a\s*>)?|<[a-z][a-z0-9-]*\s[^>]*>|(?<![^\s<(\[{'"«])(https?://[^\s<>'"]+)"#
    )
    private static let href = try? NSRegularExpression(pattern: #"(?i)\shref\s*=\s*["']?(https://[^'"\s>]+)"#)

    private static func invitedRoom(host: String, path: String) -> MeetingCallLink? {
        guard path.first == "/", !path.contains("//"), path.utf8.count <= 512,
              path.utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
        let parts = path.split(separator: "/").map(String.init)
        guard let id = parts.last else { return nil }
        let prefix = parts.dropLast()
        func digits(_ count: ClosedRange<Int>) -> Bool {
            count.contains(id.utf8.count) && id.contains(where: { $0 != "0" }) && id.utf8.allSatisfy { (48...57).contains($0) }
        }
        switch host {
        case "meet.google.com":
            guard prefix.isEmpty || prefix == ["meet"], id.lowercased() != "xxx-xxxx-xxx",
                  id.range(of: #"^[a-zA-Z]{3}-[a-zA-Z]{4}-[a-zA-Z]{3}$"#, options: .regularExpression) != nil else { return nil }
            return .init(service: .googleMeet, room: id.lowercased())
        case "telemost.yandex.ru", "telemost.yandex.com":
            guard prefix == ["j"], digits(8...16) else { return nil }
            return .init(service: .yandexTelemost, room: id)
        case "my.mts-link.ru", "events.mts-link.ru", "events.webinar.ru":
            guard parts.count == 3, parts[0] == "j", digits(1...20),
                  parts[1].utf8.count <= 20, parts[1].allSatisfy(\.isASCIIDigit) else { return nil }
            return .init(service: .mtsLink, room: parts[1] + "/" + id)
        case "teams.live.com", "teams.microsoft.com":
            if prefix == ["meet"] || prefix == ["v2", "meet"] {
                guard digits(9...16) else { return nil }
                return .init(service: .teams, room: id)
            }
            guard parts.count == 4, parts[0] == "l", parts[1] == "meetup-join", id == "0",
                  parts[2].range(of: #"^19:meeting_[a-zA-Z0-9_=-]+@thread\.v2$"#, options: .regularExpression) != nil else { return nil }
            return .init(service: .teams, room: parts[2].lowercased())
        default: break
        }
        let labels = host.components(separatedBy: ".")
        let tenant = labels[0]
        guard labels.count == 2 || (labels.count == 3 && self.validTenant(tenant)) else { return nil }
        if host == "zoom.us" || host.hasSuffix(".zoom.us") {
            if prefix == ["my"], self.namedRoom(id) { return .init(service: .zoom, room: "my/" + id.lowercased()) }
            guard prefix == ["j"] || prefix == ["s"] || prefix == ["wc", "join"] ||
                  (parts.count == 3 && parts[0] == "wc" && ["join", "start", "meeting"].contains(id)),
                  let room = self.zoomMeetingNumber(parts), (9...11).contains(room.utf8.count),
                  room.contains(where: { $0 != "0" }) else { return nil }
            return .init(service: .zoom, room: room)
        }
        if host.hasSuffix(".ktalk.ru"), tenant != "app", prefix.isEmpty, self.namedRoom(id) {
            return .init(service: .konturTalk, room: tenant + "/" + id)
        }
        if host.hasSuffix(".webex.com"), prefix == ["meet"] || prefix == ["join"], self.namedRoom(id) {
            return .init(service: .webex, room: tenant + "/" + id)
        }
        return nil
    }

    private static func validTenant(_ name: String) -> Bool {
        !["admin", "api", "auth", "help", "id", "login", "support", "www"].contains(name)
            && name.range(of: #"^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$"#, options: .regularExpression) != nil
    }

    private static func namedRoom(_ name: String) -> Bool {
        let reserved = ["account", "admin", "api", "auth", "calendar", "conference", "diagnostics", "download", "help", "home",
                        "join", "login", "logout", "meet", "meetings", "new", "oauth", "placeholder", "profile", "redirect",
                        "register", "rooms", "settings", "signin", "signup", "support", "test", "test-webrtc", "webinar"]
        return !reserved.contains(name.lowercased()) && !name.contains("..")
            && name.range(of: #"^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,126}[a-zA-Z0-9]$"#, options: .regularExpression) != nil
    }
}

// Pichi: browser tabs are read through Accessibility, which only the Mac app has. The bundled CLI
// and the portable probes compile the meeting models without the app's detection code, so they
// define PICHI_MEETING_MODELS_STANDALONE to leave this reader out.
#if os(macOS) && !PICHI_MEETING_MODELS_STANDALONE
@MainActor
enum MeetingCallLinkReader {
    private static let tabReader = MeetingModuleBrowserTabReader()

    /// A browser call is read from its open tab, which must be in a call; a desktop app gives only its service.
    static func read(_ application: MeetingApplicationIdentity, reader: (any BrowserTabReading)? = nil) async -> MeetingCallLink? {
        if let service = MeetingCallService(applicationBundleIdentifier: application.bundleIdentifier) {
            return MeetingCallLink(service: service)
        }
        guard MeetingAppRegistry.isBrowserApp(bundleIdentifier: application.bundleIdentifier),
              let processID = application.processID,
              let tab = await (reader ?? self.tabReader).frontmostTabURL(bundleIdentifier: application.bundleIdentifier, processID: processID),
              tab.callState == .inCall, tab.communicationCallState == .inCall,
              let module = tab.communicationModuleID,
              MeetingCommunicationModuleHost.snapshot.registration(host: tab.host, path: tab.path)?.module.descriptor.id == module,
              let url = URL(string: "https://" + tab.host + tab.path)
        else { return nil }
        return MeetingCallLink.invitationLink(url)
    }
}
#endif

private extension Character {
    nonisolated var isASCIIDigit: Bool {
        ("0"..."9").contains(self)
    }
}

// Pichi: the same standalone builds and the phone have no call detection, so they leave this out too.
#if os(macOS) && !PICHI_MEETING_MODELS_STANDALONE
extension MeetingAutoDetector.PromptRequest {
    nonisolated var calendarCall: MeetingCallLink? {
        if let browserCallEvidence, let url = URL(string: "https://" + browserCallEvidence) {
            return MeetingCallLink.invitationLink(url)
        }
        return MeetingCallService(applicationBundleIdentifier: self.bundleIdentifier).map { MeetingCallLink(service: $0) }
    }

    nonisolated func matchingInvite(in events: [MeetingCalendarEvent], at now: Date) -> MeetingInviteSummary? {
        // A conflicting or linkless invite is too little evidence for naming a new call on screen.
        guard let call = self.calendarCall,
              case let .matched(event) = MeetingCalendarEventMatcher.match(events: events, recordingStart: now, call: call),
              MeetingCalendarEventMatcher.isJoined(event, call: call) else { return nil }
        return MeetingInviteSummary(event)
    }
}
#endif
