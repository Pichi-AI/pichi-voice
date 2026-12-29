// Pichi: the mobile app shares these calendar types but never reads a calendar, so it links no EventKit.
#if os(macOS)
import EventKit
#endif
import Foundation

nonisolated enum MeetingCalendarAccess: Equatable {
    case notDetermined, granted, denied
}

nonisolated struct MeetingCalendarSource: Equatable, Identifiable {
    var id: String
    var title: String
    var accountTitle: String

    /// Calendars the user ranked come first, in their order; the rest keep their default order.
    static func ranked(_ calendars: [Self], order: [String]) -> [Self] {
        let positions = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: min)
        return calendars.enumerated()
            .sorted { (positions[$0.element.id] ?? order.count, $0.offset) < (positions[$1.element.id] ?? order.count, $1.offset) }
            .map(\.element)
    }
}

/// Recording only needs a bounded lookup, not account enrollment or access prompts.
/// A nil result means that the selection changed while the request was in flight.
nonisolated protocol MeetingRecordingCalendarProviding: Sendable {
    @MainActor func recordingInvitations(
        from start: Date, to end: Date, finishing: Bool, excluding: Set<String>, order: [String]
    ) async -> (events: [MeetingCalendarEvent], order: [String])?

    @MainActor func acceptsRecordingEvent(_ event: MeetingCalendarEvent) -> Bool
}

nonisolated protocol MeetingCalendarProviding: MeetingRecordingCalendarProviding {
    func access() -> MeetingCalendarAccess
    func requestAccess() async throws -> Bool
    func calendars() -> [MeetingCalendarSource]
    func events(from start: Date, to end: Date, excludingCalendarIDs: Set<String>) -> [MeetingCalendarEvent]
    func events(from start: Date, to end: Date, excludingCalendarIDs: Set<String>, forPrompt: Bool) -> [MeetingCalendarEvent]
}

nonisolated extension MeetingCalendarProviding {
    @MainActor func recordingInvitations(
        from start: Date, to end: Date, finishing _: Bool, excluding ids: Set<String>, order: [String]
    ) async -> (events: [MeetingCalendarEvent], order: [String])? {
        await Task.detached(priority: .utility) {
            let events = self.events(from: start, to: end, excludingCalendarIDs: ids)
                .filter { $0.canImport(excluding: ids) }
            let ranked = MeetingCalendarSource.ranked(self.calendars(), order: order).map(\.id)
            return (events, ranked)
        }.value
    }

    @MainActor func acceptsRecordingEvent(_ event: MeetingCalendarEvent) -> Bool { true }

    func events(from start: Date, to end: Date, excludingCalendarIDs: Set<String>, forPrompt: Bool) -> [MeetingCalendarEvent] {
        self.events(from: start, to: end, excludingCalendarIDs: excludingCalendarIDs)
    }
}

#if os(macOS)
nonisolated struct EventKitMeetingCalendarProvider: MeetingCalendarProviding {
    func access() -> MeetingCalendarAccess {
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess: .granted
        case .notDetermined: .notDetermined
        case .denied, .restricted, .writeOnly: .denied
        @unknown default: .denied
        }
    }

    func requestAccess() async throws -> Bool {
        try await EKEventStore().requestFullAccessToEvents()
    }

    func calendars() -> [MeetingCalendarSource] {
        guard self.access() == .granted else { return [] }
        return EKEventStore().calendars(for: .event)
            .map { MeetingCalendarSource(id: $0.calendarIdentifier, title: $0.title, accountTitle: $0.source.title) }
            .sorted { ($0.accountTitle, $0.title) < ($1.accountTitle, $1.title) }
    }

    /// A store caches its results, so each read uses a new one. This call blocks; stay off the main actor.
    func events(from start: Date, to end: Date, excludingCalendarIDs: Set<String>) -> [MeetingCalendarEvent] {
        self.events(from: start, to: end, excludingCalendarIDs: excludingCalendarIDs, forPrompt: false)
    }

    func events(from start: Date, to end: Date, excludingCalendarIDs: Set<String>, forPrompt: Bool) -> [MeetingCalendarEvent] {
        guard self.access() == .granted else { return [] }
        let store = EKEventStore()
        // Google and Exchange events sync on a timer; this asks for a sync that later reads see.
        if !forPrompt { store.refreshSourcesIfNecessary() }
        let events = Self.invites(in: store, from: start, to: end, excluding: excludingCalendarIDs, includePeople: !forPrompt)
        return self.access() == .granted && !Task.isCancelled ? events : []
    }

    /// All three consumers use the same admission rule. The next card and the
    /// prompt never materialize invitee names or send an invitation body to UI.
    static func next(in store: EKEventStore, from now: Date, until end: Date, excluding ids: Set<String>) -> MeetingInviteSummary? {
        guard Self().access() == .granted else { return nil }
        let events = self.invites(in: store, from: now, to: end, excluding: ids, includePeople: false, upcoming: true)
        guard Self().access() == .granted, !Task.isCancelled else { return nil }
        return MeetingInviteSummary.nextConference(in: events, excluding: ids, after: now)
    }

    private static func invites(
        in store: EKEventStore, from start: Date, to end: Date, excluding ids: Set<String>,
        includePeople: Bool, upcoming: Bool = false
    ) -> [MeetingCalendarEvent] {
        guard !Task.isCancelled, end > start else { return [] }
        let calendars = store.calendars(for: .event).filter { !ids.contains($0.calendarIdentifier) }
        // An empty calendar predicate can mean every calendar to EventKit.
        guard !calendars.isEmpty else { return [] }
        let predicate = store.predicateForEvents(withStart: start, end: end, calendars: calendars)
        var result = [MeetingCalendarEvent]()
        for event in store.events(matching: predicate) {
            guard !Task.isCancelled else { return [] }
            guard let calendarID = event.calendar?.calendarIdentifier,
                  !ids.contains(calendarID), let eventStart = event.startDate, let eventEnd = event.endDate,
                  eventStart < end, eventEnd > start, !upcoming || eventStart > start else { continue }
            let summary = MeetingInviteSummary(
                id: event.calendarItemExternalIdentifier ?? event.eventIdentifier ?? "",
                title: event.title ?? "",
                start: eventStart,
                end: eventEnd
            )
            guard var invite = self.invitation(
                summary,
                calendarID: calendarID,
                allDay: event.isAllDay,
                cancelled: event.status == .canceled,
                declined: Self.declined(event),
                fields: [event.url?.absoluteString, event.structuredLocation?.title, event.location, event.notes]
            ) else { continue }
            if includePeople {
                let people = self.attendees(of: event)
                invite.attendees = people.attendees
                invite.unnamedAttendeeCount = people.unnamedCount
            }
            result.append(invite)
        }
        return result
    }

    /// Build a transport-free invitation. Only canonical room references
    /// survive this boundary, never query parameters, bodies or passcodes.
    static func invitation(
        _ summary: MeetingInviteSummary, calendarID: String,
        allDay: Bool, cancelled: Bool, declined: @autoclosure () -> Bool,
        fields: @autoclosure () -> [String?]
    ) -> MeetingCalendarEvent? {
        guard !allDay, !cancelled, summary.end > summary.start, !declined() else { return nil }
        let label = MeetingCalendarAttendee.singleLine(summary.title)
        let links = MeetingCallLink.invitationLinks(in: (fields().compactMap { $0 } + [label]).joined(separator: "\n"))
        guard !links.isEmpty else { return nil }
        let name = label.replacingOccurrences(of: #"(?i)https?://[^\s<>]+"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let displayTitle = name.isEmpty ? AppLocalization.text("Online call") : name
        let identity = summary.id.isEmpty || summary.id.contains("://") ? displayTitle : summary.id
        return MeetingCalendarEvent(
            id: "\(identity)|\(summary.start.timeIntervalSince1970)",
            calendarID: calendarID,
            title: displayTitle,
            start: summary.start,
            end: summary.end,
            callLinks: links,
            attendees: []
        )
    }

    private static func declined(_ event: EKEvent) -> Bool {
        event.attendees?.contains { $0.isCurrentUser && $0.participantStatus == .declined } == true
    }

    private static func attendees(of event: EKEvent) -> (attendees: [MeetingCalendarAttendee], unnamedCount: Int) {
        let organizerURL = event.organizer?.url.absoluteString
        let participants = ([event.organizer].compactMap { $0 } + (event.attendees ?? []))
            .filter { $0.participantType != .room && $0.participantType != .resource }
        let attendees = participants.compactMap { participant in
            MeetingCalendarAttendee(
                url: participant.url.absoluteString,
                name: participant.name,
                isCurrentUser: participant.isCurrentUser,
                isOrganizer: participant.url.absoluteString == organizerURL,
                response: Self.response(participant.participantStatus)
            )
        }
        return (MeetingCalendarAttendee.merged(attendees), participants.count - attendees.count)
    }

    private static func response(_ status: EKParticipantStatus) -> MeetingCalendarResponse {
        switch status {
        case .accepted: .accepted
        case .declined: .declined
        case .tentative: .tentative
        case .pending: .pending
        default: .unknown
        }
    }
}
#else
/// Pichi: the mobile app's coordinator default. It has no calendar access and finds no events.
nonisolated struct MeetingUnavailableCalendarProvider: MeetingCalendarProviding {
    func access() -> MeetingCalendarAccess { .denied }
    func requestAccess() async throws -> Bool { false }
    func calendars() -> [MeetingCalendarSource] { [] }
    func events(from start: Date, to end: Date, excludingCalendarIDs: Set<String>) -> [MeetingCalendarEvent] { [] }
}
#endif
