import CryptoKit
import Foundation

nonisolated enum MeetingCalendarResponse: String, Codable {
    case accepted, declined, tentative, pending, unknown
}

/// Saved with the meeting, so it keeps names only: no email addresses reach the manifest.
nonisolated struct MeetingCalendarAttendee: Codable, Equatable, Identifiable {
    /// A digest of the invite address, enough to merge one person's organizer and attendee rows.
    var id: String
    var displayName: String
    var isCurrentUser: Bool
    var isOrganizer: Bool
    var response: MeetingCalendarResponse

    /// EventKit exposes email only through the participant URL, and often omits the name.
    init?(
        url: String?,
        name: String?,
        isCurrentUser: Bool,
        isOrganizer: Bool,
        response: MeetingCalendarResponse
    ) {
        let rawURL = url?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let email = Self.email(from: rawURL)
        let trimmedName = Self.singleLine(name)
        let usableName = trimmedName.contains("@") ? "" : trimmedName
        guard let displayName = usableName.isEmpty ? email.map(Self.name(fromEmail:)) : usableName,
              !displayName.isEmpty
        else { return nil }
        guard let key = email ?? (rawURL.isEmpty ? nil : rawURL.lowercased()) else { return nil }
        self.id = SHA256.hash(data: Data(key.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        self.displayName = displayName
        self.isCurrentUser = isCurrentUser
        self.isOrganizer = isOrganizer
        self.response = response
    }

    static func merged(_ attendees: [Self]) -> [Self] {
        var result: [Self] = []
        for attendee in attendees {
            guard let index = result.firstIndex(where: { $0.id == attendee.id }) else {
                result.append(attendee)
                continue
            }
            result[index].isCurrentUser = result[index].isCurrentUser || attendee.isCurrentUser
            result[index].isOrganizer = result[index].isOrganizer || attendee.isOrganizer
            if result[index].response == .unknown { result[index].response = attendee.response }
        }
        return result
    }

    /// Invitations come from other people, and these strings reach summary prompts.
    static func singleLine(_ value: String?) -> String {
        (value ?? "").components(separatedBy: .newlines)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
    }

    private static func email(from url: String) -> String? {
        var value = url
        if value.lowercased().hasPrefix("mailto:") { value.removeFirst("mailto:".count) }
        value = value.removingPercentEncoding ?? value
        guard !value.contains("/"), value.filter({ $0 == "@" }).count == 1,
              !value.hasPrefix("@"), !value.hasSuffix("@")
        else { return nil }
        return value.lowercased()
    }

    private static func name(fromEmail email: String) -> String {
        let local = email.prefix { $0 != "@" }.prefix { $0 != "+" }
        return local.split(whereSeparator: { ".-_".contains($0) })
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined(separator: " ")
    }
}

nonisolated struct MeetingCalendarEvent: Codable, Equatable, Identifiable {
    var id: String
    var calendarID: String
    var title: String
    var start: Date
    var end: Date
    // Optional so events saved before call links still decode.
    // swiftlint:disable:next discouraged_optional_collection
    var callLinks: [MeetingCallLink]? = nil
    var attendees: [MeetingCalendarAttendee]
    /// Invitees with no usable name or email. They still count as people on the call.
    var unnamedAttendeeCount: Int? = nil

    init(
        id: String,
        calendarID: String,
        title: String,
        start: Date,
        end: Date,
        callLinks: [MeetingCallLink] = [],
        attendees: [MeetingCalendarAttendee],
        unnamedAttendeeCount: Int? = nil
    ) {
        self.id = id
        self.calendarID = calendarID
        self.title = title
        self.start = start
        self.end = end
        self.callLinks = callLinks
        self.attendees = attendees
        self.unnamedAttendeeCount = unnamedAttendeeCount
    }

    /// A directly connected calendar has a per-account opaque identifier.
    var isDirectInvitation: Bool { self.calendarID.hasPrefix("direct.") }

    var currentUser: MeetingCalendarAttendee? {
        self.attendees.first(where: \.isCurrentUser)
    }

    /// Declined invitees are not expected to speak.
    var otherAttendees: [MeetingCalendarAttendee] {
        self.attendees.filter { !$0.isCurrentUser && $0.response != .declined }
    }

    var isDeclinedByCurrentUser: Bool {
        self.currentUser?.response == .declined
    }

    /// Require a room at the boundary for new imports. Older, manually linked
    /// events can still be decoded, shown and unlinked.
    func canImport(excluding ids: Set<String>) -> Bool {
        self.end > self.start && !ids.contains(self.calendarID) && !self.isDeclinedByCurrentUser &&
            self.callLinks?.contains { !($0.room?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) } == true
    }
}

nonisolated struct MeetingCalendarLink: Codable, Equatable {
    enum Source: String, Codable {
        case automatic, user
    }

    var event: MeetingCalendarEvent
    var source: Source
    /// Set only when the event title replaced an automatic or generated title, so unlinking can restore it.
    var replacedTitle: String? = nil
    var replacedTitleBase: String? = nil
}

extension MeetingSession {
    /// Reading a direct calendar authorizes the local match. Do not carry an
    /// imported subject into a model request or a protected transcript.
    /// Use the same provenance as unlinking, so a user's own title survives.
    nonisolated func titleForProcessing(_ proposed: String) -> String {
        guard let link = self.calendarLink, link.event.isDirectInvitation,
              link.replacedTitle != nil, self.title == link.event.title else { return proposed }
        return AppLocalization.text("Online call")
    }

    /// A title the user typed is never replaced. An automatic or generated one is.
    nonisolated mutating func linkCalendarEvent(_ event: MeetingCalendarEvent, source: MeetingCalendarLink.Source) {
        self.unlinkCalendarEvent(declined: false)
        var link = MeetingCalendarLink(event: event, source: source)
        if self.defaultTitleBase != nil || self.isShowingGeneratedTitle {
            link.replacedTitle = self.title
            link.replacedTitleBase = self.defaultTitleBase
            self.title = event.title
            self.defaultTitleBase = nil
            self.automaticTitle = nil
        }
        self.calendarLink = link
        self.calendarLinkDeclined = nil
        self.updatedAt = Date()
    }

    nonisolated mutating func unlinkCalendarEvent(declined: Bool) {
        if let link = self.calendarLink {
            if let title = link.replacedTitle, self.title == link.event.title {
                self.title = title
                self.defaultTitleBase = link.replacedTitleBase
            }
            self.calendarLink = nil
            self.updatedAt = Date()
        }
        if declined { self.calendarLinkDeclined = true }
    }
}

/// Only the fields displayed before a recording. No attendee names or invitation body leave the query.
nonisolated struct MeetingInviteSummary: Equatable, Identifiable {
    let id: String
    let title: String
    let start: Date
    let end: Date

    init(_ event: MeetingCalendarEvent) {
        self.init(id: event.id, title: event.title, start: event.start, end: event.end)
    }

    init(id: String, title: String, start: Date, end: Date) {
        self.id = id
        self.title = title
        self.start = start
        self.end = end
    }

    /// The soonest meeting that hasn't started, so a long one in progress never hides it.
    static func next(in invites: [Self], after now: Date) -> Self? {
        invites.filter { $0.start > now && $0.end > $0.start }
            .min { ($0.start, $0.title, $0.id) < ($1.start, $1.title, $1.id) }
    }

    static func nextConference(in events: [MeetingCalendarEvent], excluding ids: Set<String>, after now: Date) -> Self? {
        self.next(in: events.filter { $0.canImport(excluding: ids) }.map(Self.init), after: now)
    }
}
