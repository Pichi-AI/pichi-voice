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

/// A fresh range query, never a persistent event cache. The servers expand recurring series,
/// so the returned dates already include exceptions and daylight saving transitions.
nonisolated struct DirectCalendarAPI: Sendable {
    let account: DirectCalendarAccount
    let http: any AccountHTTPRequesting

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
        try await self.pages(url, token: token) { row in
            if let event = self.invitation(row, in: calendar), event.start < end, event.end > start {
                batch.events.append(event)
                // Ignore an older synchronized copy of this exact moved occurrence only.
                if let original = Self.originalStart(row), original != event.start,
                   let uid = (row["iCalUID"] ?? row["iCalUId"] ?? row["ical_uid"]) as? String {
                    batch.superseded.insert(Self.digest(uid) + "|\(original.timeIntervalSince1970)")
                }
            }
        }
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
                "showDeleted": "false", "maxResults": "10",
                "fields": "nextPageToken,items(id,iCalUID,status,summary,start,end,originalStartTime,hangoutLink,conferenceData(entryPoints(entryPointType,uri)),attendees(self,responseStatus),location,description)",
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
            let data = try await self.http.request(request)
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
            if self.account.provider == .yandex { try await Task.sleep(for: .milliseconds(220)) }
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

    private func invitation(_ row: Row, in calendar: DirectCalendarEntry) -> MeetingCalendarEvent? {
        guard let start = Self.date(row["start"]), let end = Self.date(row["end"]), end > start,
              let remote = (row["id"] ?? row["event_id"]) as? String, !remote.isEmpty else { return nil }
        let uid = (row["iCalUID"] ?? row["iCalUId"] ?? row["ical_uid"]) as? String
        let id = uid.flatMap { $0.isEmpty ? nil : $0 } ?? calendar.source.id + "|" + remote
        let label = (row["summary"] ?? row["subject"]) as? String ?? ""
        let summary = MeetingInviteSummary(id: Self.digest(id), title: label, start: start, end: end)
        var fields = [String?]()
        switch self.account.provider {
        case .google:
            guard row["status"] as? String != "cancelled",
                  (row["attendees"] as? [Row])?.contains(where: {
                      $0["self"] as? Bool == true && $0["responseStatus"] as? String == "declined"
                  }) != true else { return nil }
            let entries = (row["conferenceData"] as? Row)?["entryPoints"] as? [Row] ?? []
            fields = entries.filter { $0["entryPointType"] as? String == "video" }.map { $0["uri"] as? String }
            fields.append(row["hangoutLink"] as? String)
        case .outlook:
            guard row["type"] as? String != "seriesMaster", row["isCancelled"] as? Bool != true,
                  row["isAllDay"] as? Bool != true, (row["responseStatus"] as? Row)?["response"] as? String != "declined" else { return nil }
            fields = [(row["onlineMeeting"] as? Row)?["joinUrl"] as? String,
                      (row["location"] as? Row)?["displayName"] as? String, (row["body"] as? Row)?["content"] as? String]
        case .yandex:
            guard (row["calendars"] as? [Row])?.contains(where: { $0["calendar_id"] as? String == calendar.remoteID }) == true else { return nil }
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
        guard let value = raw as? Row, value["date"] == nil,
              let text = (value["dateTime"] ?? value["date_time"]) as? String else { return nil }
        let zone = (value["timeZone"] ?? value["time_zone"]) as? String
        if let absolute = try? Date(text, strategy: .iso8601) { return absolute }
        if let absolute = try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) { return absolute }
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
