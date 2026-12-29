#if os(macOS)
import CryptoKit
import Foundation

/// The profile preferences contain only the slot and opaque, explicitly selected calendar IDs.
/// Provider calendar IDs can be email addresses. Resolve them in memory, never in defaults.
nonisolated struct DirectCalendarAccount: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let provider: DirectCalendarProvider
    let number: Int
    var selection: Set<String> = []
    var removalPending = false

    var title: String { AppLocalization.text(self.provider.title) + " · " + String(self.number) }

    func sourceID(_ remoteID: String) -> String {
        let hash = SHA256.hash(data: Data((self.id.uuidString + "|" + remoteID).utf8))
        return "direct." + Data(hash).accountBase64URL
    }
}

nonisolated struct DirectCalendarEntry: Sendable {
    let source: MeetingCalendarSource
    let remoteID: String
}

/// Apply the same limit to every page, including discovery and concurrent reads.
/// A suspended caller owns no permit. Cancellation wakes its AsyncStream waiter.
private actor CalendarRequestLimit {
    private var active = 0
    private var waiters = [UUID: AsyncStream<Void>.Continuation]()
    private var nextStart = ContinuousClock.now

    func request(_ request: URLRequest, provider: DirectCalendarProvider, http: any AccountHTTPRequesting) async throws -> Data {
        while true {
            try Task.checkCancellation()
            if self.active >= 4 {
                let id = UUID()
                let signal = AsyncStream<Void>.makeStream()
                self.waiters[id] = signal.continuation
                var iterator = signal.stream.makeAsyncIterator()
                _ = await iterator.next()
                self.waiters[id] = nil
            } else if ContinuousClock.now < self.nextStart {
                try await Task.sleep(until: self.nextStart, clock: .continuous)
            } else { break }
        }
        let interval: Duration = switch provider {
        case .google: .milliseconds(105)
        case .outlook: .zero
        case .yandex: .milliseconds(220)
        }
        self.nextStart = ContinuousClock.now.advanced(by: interval)
        self.active += 1
        defer {
            self.active -= 1
            for waiter in self.waiters.values { waiter.finish() }
            self.waiters.removeAll()
        }
        return try await http.request(request)
    }
}

/// A fresh range query, never a persistent event cache. The servers expand recurring series,
/// so the returned dates already include exceptions and daylight saving transitions.
nonisolated struct DirectCalendarAPI: Sendable {
    let account: DirectCalendarAccount
    let http: any AccountHTTPRequesting
    private let limit = CalendarRequestLimit()

    private typealias Row = [String: Any]

    func calendars(token: String) async throws -> [DirectCalendarEntry] {
        let url: URL
        switch self.account.provider {
        case .google:
            url = try Self.url("https://www.googleapis.com/calendar/v3/users/me/calendarList", [
                "fields": "nextPageToken,items(id,summary,summaryOverride,deleted,accessRole)",
                "showHidden": "true", "minAccessRole": "reader",
            ])
        case .outlook:
            url = try Self.url("https://graph.microsoft.com/v1.0/me/calendars", ["$select": "id,name"])
        case .yandex:
            url = try Self.url("https://cloud-api.yandex.net/v1/calendar/user-calendars", ["limit": "100"])
        }
        var entries = [DirectCalendarEntry]()
        var seen = Set<String>()
        try await self.pages(url, token: token) { row in
            guard let id = (row["id"] ?? row["calendar_id"]) as? String, !id.isEmpty, id.utf8.count <= 2048,
                  id != ".", id != "..", !id.contains(","), row["deleted"] as? Bool != true,
                  row["accessRole"] as? String != "freeBusyReader", seen.insert(id).inserted else { return }
            let name = (row["summaryOverride"] ?? row["summary"] ?? row["name"]) as? String
            let title = MeetingCalendarAttendee.singleLine(name)
            guard !title.isEmpty else { return }
            let source = MeetingCalendarSource(id: self.account.sourceID(id), title: title, accountTitle: self.account.title)
            entries.append(DirectCalendarEntry(source: source, remoteID: id))
        }
        return entries
    }

    func events(calendar: DirectCalendarEntry, from start: Date, to end: Date, token: String) async throws -> DirectCalendarReader.Result {
        let url = try self.eventURL(calendar.remoteID, from: start, to: end)
        var batch = DirectCalendarReader.Result()
        // A Google tombstone may contain only its provider ID. It can remove
        // that entry on this calendar, never a whole series or another account.
        var removed = Set<String>()
        var active = [(remote: String, event: MeetingCalendarEvent)]()
        try await self.pages(url, token: token) { row in
            guard let remote = self.remoteID(row) else { return }
            if self.account.provider == .yandex {
                guard (row["calendars"] as? [Row])?.contains(where: { $0["calendar_id"] as? String == calendar.remoteID }) == true else { return }
            }
            let original = Self.originalStart(row)
            let actual = Self.date(row["start"])
            // Invalidate only a proven occurrence. A personal decline or incomplete
            // status is not evidence against a different account's invitation.
            if self.isCancelled(row) {
                removed.insert(remote)
                if let uid = self.uid(row), let occurrence = original ?? actual {
                    batch.superseded.insert(Self.digest(uid) + "|\(occurrence.timeIntervalSince1970)")
                }
                return
            }
            guard let actual, let finish = Self.date(row["end"]), finish > actual else { return }
            switch self.account.provider {
            case .google: guard Self.googleAdmits(row) else { return }
            case .outlook: guard Self.graphAdmits(row) else { return }
            case .yandex: break
            }
            // The moved instance can lose its room. Retire the stale copy
            // before checking the replacement for an explicit video link.
            if let original, original != actual, let uid = self.uid(row) {
                batch.superseded.insert(Self.digest(uid) + "|\(original.timeIntervalSince1970)")
            }
            guard actual < end, finish > start,
                  let event = self.invitation(row, remote: remote, start: actual, end: finish, in: calendar) else { return }
            active.append((remote, event))
        }
        batch.events = active.compactMap { removed.contains($0.remote) ? nil : $0.event }
        return batch
    }

    private func eventURL(_ id: String, from start: Date, to end: Date) throws -> URL {
        let safe = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        guard let segment = id.addingPercentEncoding(withAllowedCharacters: safe) else { throw AccountError.invalidResponse }
        let lower = start.ISO8601Format()
        let upper = end.ISO8601Format()
        switch self.account.provider {
        case .google:
            return try Self.url("https://www.googleapis.com/calendar/v3/calendars/\(segment)/events", [
                "timeMin": lower, "timeMax": upper, "timeZone": "UTC", "singleEvents": "true",
                "showDeleted": "true", "maxResults": "10",
                "fields": "nextPageToken,items(id,iCalUID,status,summary,start,end,originalStartTime,hangoutLink,conferenceData(entryPoints(entryPointType,uri)),attendeesOmitted,attendees(self,responseStatus),location,description)",
            ])
        case .outlook:
            // Reading the body is needed for non-Teams rooms. Calendars.ReadBasic omits it.
            return try Self.url("https://graph.microsoft.com/v1.0/me/calendars/\(segment)/calendarView", [
                "startDateTime": lower, "endDateTime": upper, "$top": "10",
                "$select": "id,iCalUId,subject,start,end,originalStart,isAllDay,isCancelled,responseStatus,type,onlineMeeting,location,body",
            ])
        case .yandex:
            return try Self.url("https://cloud-api.yandex.net/v1/calendar/events", [
                "calendar_ids": id, "from": lower, "to": upper, "time_zone": "UTC", "limit": "10",
                "include_declined_events": "false",
            ])
        }
    }

    private static func url(_ base: String, _ query: [String: String]) throws -> URL {
        var parts = URLComponents(string: base)
        parts?.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        let encoded = parts?.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        parts?.percentEncodedQuery = encoded
        guard let url = parts?.url else { throw AccountError.invalidConfiguration }
        return url
    }

    private func pages(_ first: URL, token: String, accept: (Row) -> Void) async throws {
        var url = first
        var seen = Set<URL>()
        for _ in 0..<50 {
            try Task.checkCancellation()
            guard seen.insert(url).inserted else { throw AccountError.invalidResponse }
            var request = URLRequest(url: url, timeoutInterval: 8)
            let auth = self.account.provider == .yandex ? "OAuth " : "Bearer "
            request.setValue(auth + token, forHTTPHeaderField: "Authorization")
            if self.account.provider == .outlook { request.setValue("outlook.timezone=\"UTC\"", forHTTPHeaderField: "Prefer") }
            let data = try await self.limit.request(request, provider: self.account.provider, http: self.http)
            try Task.checkCancellation()
            let key = self.account.provider == .outlook ? "value" : "items"
            guard let page = try JSONSerialization.jsonObject(with: data) as? Row,
                  let rows = page[key] as? [Row] else { throw AccountError.invalidResponse }
            for row in rows {
                try Task.checkCancellation()
                accept(row)
            }
            guard let next = try self.next(page, first: first) else { return }
            url = next
        }
        throw AccountError.invalidResponse
    }

    private func next(_ page: Row, first: URL) throws -> URL? {
        if self.account.provider == .outlook {
            guard let raw = page["@odata.nextLink"] as? String else { return nil }
            guard let next = URLComponents(string: raw), next.scheme == "https", next.host == first.host,
                  next.port == nil, next.user == nil, next.password == nil, next.fragment == nil,
                  next.path == first.path(percentEncoded: false), let url = next.url else { throw AccountError.invalidResponse }
            return url
        }
        let google = self.account.provider == .google
        guard let cursor = page[google ? "nextPageToken" : "iteration_key"] as? String, !cursor.isEmpty else { return nil }
        var next = URLComponents(url: first, resolvingAgainstBaseURL: false)
        next?.queryItems?.append(URLQueryItem(name: google ? "pageToken" : "iteration_key", value: cursor))
        let encoded = next?.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        next?.percentEncodedQuery = encoded
        guard let url = next?.url else { throw AccountError.invalidResponse }
        return url
    }

    private func remoteID(_ row: Row) -> String? {
        guard let id = row[self.account.provider == .yandex ? "event_id" : "id"] as? String,
              !id.isEmpty, id.utf8.count <= 2048 else { return nil }
        return id
    }

    private func uid(_ row: Row) -> String? {
        let key = switch self.account.provider {
        case .google: "iCalUID"
        case .outlook: "iCalUId"
        case .yandex: "ical_uid"
        }
        guard let id = row[key] as? String, !id.isEmpty, id.utf8.count <= 4096 else { return nil }
        return id
    }

    private static func flag(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    private func isCancelled(_ row: Row) -> Bool {
        switch self.account.provider {
        case .google: row["status"] as? String == "cancelled"
        case .outlook: Self.flag(row["isCancelled"]) == true
        // Yandex returns expanded, non-deleted occurrences. It does not expose
        // an isCancelled flag or tombstones in this endpoint.
        case .yandex: false
        }
    }

    private static func googleAdmits(_ row: Row) -> Bool {
        // Google defines confirmed as the default and self as false when omitted.
        if let status = row["status"] {
            guard let status = status as? String, ["confirmed", "tentative"].contains(status) else { return false }
        }
        if let omitted = row["attendeesOmitted"], self.flag(omitted) != false { return false }
        guard let raw = row["attendees"] else { return true }
        guard let attendees = raw as? [Row] else { return false }
        for attendee in attendees {
            guard let value = attendee["self"] else { continue }
            guard let current = self.flag(value) else { return false }
            guard current else { continue }
            guard let status = attendee["responseStatus"] as? String,
                  ["needsAction", "tentative", "accepted"].contains(status) else { return false }
        }
        return true
    }

    private static func graphAdmits(_ row: Row) -> Bool {
        guard let type = row["type"] as? String, ["singleInstance", "occurrence", "exception"].contains(type),
              self.flag(row["isCancelled"]) == false, self.flag(row["isAllDay"]) == false,
              let response = (row["responseStatus"] as? Row)?["response"] as? String else { return false }
        return ["none", "organizer", "tentativelyAccepted", "accepted", "notResponded"].contains(response)
    }

    private func invitation(_ row: Row, remote: String, start: Date, end: Date, in calendar: DirectCalendarEntry) -> MeetingCalendarEvent? {
        let id = self.uid(row) ?? calendar.source.id + "|" + remote
        let label = (row["summary"] ?? row["subject"]) as? String ?? ""
        let summary = MeetingInviteSummary(id: Self.digest(id), title: label, start: start, end: end)
        var fields = [String?]()
        switch self.account.provider {
        case .google:
            let entries = (row["conferenceData"] as? Row)?["entryPoints"] as? [Row] ?? []
            fields = entries.filter { $0["entryPointType"] as? String == "video" }.map { $0["uri"] as? String }
            fields.append(row["hangoutLink"] as? String)
        case .outlook:
            fields = [(row["onlineMeeting"] as? Row)?["joinUrl"] as? String,
                      (row["location"] as? Row)?["displayName"] as? String, (row["body"] as? Row)?["content"] as? String]
        case .yandex:
            let conference = (row["conference"] as? Row)?["conference_data"] as? Row
            let connections = conference?["connections"] as? [Row] ?? []
            fields = connections.filter { $0["type"] as? String == "VIDEO" }.map { $0["uri"] as? String }
        }
        fields.append(row["location"] as? String)
        fields.append(row["description"] as? String)
        return EventKitMeetingCalendarProvider.invitation(
            summary, calendarID: calendar.source.id, allDay: false, cancelled: false, declined: false, fields: fields
        )
    }

    static func digest(_ uid: String) -> String {
        Data(SHA256.hash(data: Data(uid.utf8))).accountBase64URL
    }

    private static func originalStart(_ row: Row) -> Date? {
        if let original = row["originalStartTime"] { return self.date(original) }
        if let text = (row["originalStart"] ?? row["recurrence_id"]) as? String {
            return self.date(["dateTime": text, "timeZone": "UTC"])
        }
        return nil
    }

    private static func date(_ raw: Any?) -> Date? {
        guard let value = raw as? Row, value["date"] == nil || value["date"] is NSNull,
              let text = (value["dateTime"] ?? value["date_time"]) as? String else { return nil }
        let zone = (value["timeZone"] ?? value["time_zone"]) as? String
        if text.range(of: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,9})?(Z|[+-]\d{2}:\d{2})$"#, options: .regularExpression) != nil {
            let style = Date.ISO8601FormatStyle(includingFractionalSeconds: text.contains("."))
            return try? Date(text, strategy: style)
        }
        guard let zone, let tz = TimeZone(identifier: zone),
              text.range(of: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,9})?$"#, options: .regularExpression) != nil else { return nil }
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = tz
        format.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return format.date(from: String(text.prefix(19)))
    }
}
#endif
