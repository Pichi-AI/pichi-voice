#if os(macOS)
import Foundation

/// One owner per connection. Only calendar names and opaque selection IDs go to the view.
/// All authenticated work shares the same session and refresh operation until retirement.
actor DirectCalendarReader {
    let client: DirectCalendarClient?
    let api: DirectCalendarAPI
    let credentials: any DirectCalendarCredentials
    private var catalog = [DirectCalendarEntry]()
    private var loaded = false
    private var attemptedSave = false
    private var catalogTask: Task<[MeetingCalendarSource], Error>?
    private var refreshTask: Task<DirectCalendarGrant, Error>?
    private var stopped = false

    init(account: DirectCalendarAccount, client: DirectCalendarClient?, credentials: any DirectCalendarCredentials, http: any AccountHTTPRequesting) {
        self.client = client
        self.credentials = credentials
        self.api = DirectCalendarAPI(account: account, http: http)
    }

    private func checkActive() throws {
        guard !self.stopped, !self.api.account.removalPending else { throw CancellationError() }
        try Task.checkCancellation()
    }

    func connect(browser: any AccountBrowserAuthenticating) async throws -> [MeetingCalendarSource] {
        try self.checkActive()
        guard let client else { throw AccountError.unconfigured }
        let grant = try await client.signIn(using: browser, http: self.api.http)
        try self.checkActive()
        let entries = try await self.api.calendars(token: grant.access)
        try self.checkActive()
        guard !entries.isEmpty else { throw AccountError.permissionDenied }
        self.attemptedSave = true
        try self.credentials.write(grant)
        self.catalog = entries
        self.loaded = true
        return entries.map(\.source)
    }

    private func token() async throws -> String {
        try self.checkActive()
        guard let client else { throw AccountError.unconfigured }
        if let refreshTask { return try await refreshTask.value.access }
        let grant = try self.credentials.read()
        guard grant.clientID == client.clientID else { throw AccountError.reauthenticationRequired }
        if grant.expires.timeIntervalSinceNow > 60 { return grant.access }
        let task = Task {
            let fresh = try await client.refresh(grant, http: self.api.http)
            try self.checkActive()
            try self.credentials.write(fresh)
            return fresh
        }
        self.refreshTask = task
        defer { self.refreshTask = nil }
        return try await task.value.access
    }

    func calendars() async throws -> [MeetingCalendarSource] {
        try self.checkActive()
        if let catalogTask { return try await catalogTask.value }
        let task = Task { try await self.loadCatalog() }
        self.catalogTask = task
        defer { self.catalogTask = nil }
        return try await task.value
    }

    private func loadCatalog() async throws -> [MeetingCalendarSource] {
        let token = try await self.token()
        try self.checkActive()
        let entries = try await self.api.calendars(token: token)
        try self.checkActive()
        self.catalog = entries
        self.loaded = true
        return entries.map(\.source)
    }

    struct Result: Sendable {
        var events = [MeetingCalendarEvent]()
        var superseded = Set<String>()
        var failed = false
    }

    func events(selected: Set<String>, from start: Date, to end: Date) async -> Result {
        guard !selected.isEmpty, start < end else { return Result() }
        var result = Result()
        do {
            if !self.loaded { _ = try await self.calendars() }
            let calendars = self.catalog.filter { selected.contains($0.source.id) }
            result.failed = calendars.count != selected.count
            guard !calendars.isEmpty else { return result }
            let token = try await self.token()
            for entry in calendars {
                try self.checkActive()
                if self.api.account.provider == .yandex { try await Task.sleep(for: .milliseconds(220)) }
                do {
                    let batch = try await self.api.events(calendar: entry, from: start, to: end, token: token)
                    try self.checkActive()
                    result.events.append(contentsOf: batch.events)
                    result.superseded.formUnion(batch.superseded)
                } catch {
                    try self.checkActive()
                    result.failed = true
                }
            }
        } catch {
            return Result(failed: true)
        }
        return result
    }

    func abandonEnrollment() async throws {
        try await self.stop(removing: self.attemptedSave)
    }

    func stop(removing: Bool) async throws {
        self.stopped = true
        self.catalog = []
        self.loaded = false
        self.catalogTask?.cancel()
        self.refreshTask?.cancel()
        await self.api.http.shutdown()
        _ = await self.catalogTask?.result
        _ = await self.refreshTask?.result
        if removing { try self.credentials.remove() }
    }
}

/// Merge after strict admission. Preserve the user's calendar ranking and separate actual
/// occurrences of a recurring room. Providers may translate the same invitation's title.
nonisolated enum MeetingCalendarSnapshot {
    static func merge(_ events: [MeetingCalendarEvent], excluding ids: Set<String>, order: [String], superseded: Set<String> = []) -> [MeetingCalendarEvent] {
        let positions = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: min)
        let eligible = events.filter { $0.canImport(excluding: ids) }.sorted {
            let left = positions[$0.calendarID] ?? order.count
            let right = positions[$1.calendarID] ?? order.count
            return (left, $0.start, $0.calendarID, $0.id) < (right, $1.start, $1.calendarID, $1.id)
        }
        var result = [MeetingCalendarEvent]()
        var seen = Set<Occurrence>()
        var identities = [String: Set<MeetingCallLink>]()
        for event in eligible {
            // EventKit supplies the unmodified external UID in the existing id. Normalize
            // it only in memory, leaving stored Apple links and their identifiers unchanged.
            let suffix = "|\(event.start.timeIntervalSince1970)"
            let identity = event.calendarID.hasPrefix("direct.") || !event.id.hasSuffix(suffix)
                ? event.id : DirectCalendarAPI.digest(String(event.id.dropLast(suffix.count))) + suffix
            guard !superseded.contains(identity) else { continue }
            let key = Occurrence(start: event.start, end: event.end, rooms: Set(event.callLinks ?? []))
            if !identity.isEmpty {
                if let other = identities[identity], !other.isDisjoint(with: key.rooms) { continue }
                identities[identity, default: []].formUnion(key.rooms)
            }
            if seen.insert(key).inserted { result.append(event) }
        }
        return result
    }

    private struct Occurrence: Hashable {
        let start: Date
        let end: Date
        let rooms: Set<MeetingCallLink>
    }
}
#endif
