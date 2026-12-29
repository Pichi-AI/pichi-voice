#if os(macOS)
import Foundation

/// A catalog load or token rotation can serve the home card and a call prompt at
/// the same time. Cancelling one consumer must not cancel the other's request.
/// The actor retains the flight until its task has actually finished.
private nonisolated final class CalendarFlight<Value: Sendable>: @unchecked Sendable {
    let task: Task<Value, Error>
    private let lock = NSLock()
    private var consumers = Set<UUID>()

    init(_ task: Task<Value, Error>) { self.task = task }

    func value() async throws -> Value {
        let id = UUID()
        _ = self.lock.withLock { self.consumers.insert(id) }
        defer { _ = self.lock.withLock { self.consumers.remove(id) } }
        return try await withTaskCancellationHandler {
            let result = try await self.task.value
            try Task.checkCancellation()
            return result
        } onCancel: {
            let last = self.lock.withLock { self.consumers.remove(id) != nil && self.consumers.isEmpty }
            if last { self.task.cancel() }
        }
    }
}

/// One owner per connection. Only calendar names and opaque selection IDs go to the view.
/// All authenticated work shares the same session and refresh operation until retirement.
actor DirectCalendarReader {
    let client: DirectCalendarClient?
    let api: DirectCalendarAPI
    let credentials: any DirectCalendarCredentials
    private var catalog = [DirectCalendarEntry]()
    private var loaded = false
    private var attemptedSave = false
    private var catalogTask: CalendarFlight<[MeetingCalendarSource]>?
    private var refreshTask: CalendarFlight<DirectCalendarGrant>?
    private var stopped = false
    private(set) var needsSignIn = false

    init(account: DirectCalendarAccount, client: DirectCalendarClient?, credentials: any DirectCalendarCredentials, http: any AccountHTTPRequesting) {
        self.client = client
        self.credentials = credentials
        self.api = DirectCalendarAPI(account: account, http: http)
    }

    private func checkActive() throws {
        if self.needsSignIn { throw AccountError.reauthenticationRequired }
        guard !self.stopped, !self.api.account.removalPending else { throw CancellationError() }
        try Task.checkCancellation()
    }

    /// A rejected account is inert until the user disconnects it. Keep the credential
    /// for that explicit action because the shared transport also maps HTTP 400 here.
    private func pauseAfterRejection() async {
        guard !self.stopped, !Task.isCancelled else { return }
        self.needsSignIn = true
        try? await self.stop(removing: false)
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
        if let refreshTask { return try await refreshTask.value().access }
        let grant = try self.credentials.read()
        guard grant.clientID == client.clientID else { throw AccountError.reauthenticationRequired }
        let renewable = client.provider != .yandex && grant.refresh?.isEmpty == false
        if grant.expires.timeIntervalSinceNow > (renewable ? 60 : 0) { return grant.access }
        let task = CalendarFlight(Task {
            let fresh = try await client.refresh(grant, http: self.api.http)
            try self.checkActive()
            try self.credentials.write(fresh)
            return fresh
        })
        self.refreshTask = task
        defer { self.refreshTask = nil }
        return try await task.value().access
    }

    func calendars() async throws -> [MeetingCalendarSource] {
        try self.checkActive()
        do {
            if let catalogTask { return try await catalogTask.value() }
            let task = CalendarFlight(Task { try await self.loadCatalog() })
            self.catalogTask = task
            defer { self.catalogTask = nil }
            return try await task.value()
        } catch AccountError.reauthenticationRequired {
            await self.pauseAfterRejection()
            throw AccountError.reauthenticationRequired
        }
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
        var authorizationRejected = false
    }

    /// Publish each completed calendar as soon as its pages are validated. Limit
    /// fan-out even if the account has hundreds of selected calendars.
    func events(
        selected: Set<String>, from start: Date, to end: Date,
        catalogChanged: @Sendable @escaping ([MeetingCalendarSource]) -> Void = { _ in },
        publish: @Sendable @escaping (Result) -> Void
    ) async -> Bool {
        guard !selected.isEmpty, start < end else { return true }
        do {
            try self.checkActive()
            if !self.loaded {
                let sources = try await self.calendars()
                try self.checkActive()
                catalogChanged(sources)
            }
            try self.checkActive()
            let calendars = self.catalog.filter { selected.contains($0.source.id) }
            guard !calendars.isEmpty else { return false }
            let token = try await self.token()
            try self.checkActive()
            let api = self.api
            return await withTaskGroup(of: Result?.self) { group in
                var complete = calendars.count == selected.count
                var checkedAccount = false
                var entries = calendars.makeIterator()
                func enqueue(_ entry: DirectCalendarEntry) {
                    group.addTask {
                        do {
                            try Task.checkCancellation()
                            return try await api.events(calendar: entry, from: start, to: end, token: token)
                        } catch AccountError.reauthenticationRequired {
                            return Result(failed: true, authorizationRejected: true)
                        } catch { return Result(failed: true) }
                    }
                }
                for _ in 0..<4 {
                    if let entry = entries.next() { enqueue(entry) }
                }
                for await batch in group {
                    guard !self.stopped, !Task.isCancelled else { group.cancelAll(); return false }
                    guard let batch else { continue }
                    if !batch.failed { checkedAccount = true }
                    if batch.authorizationRejected, !checkedAccount {
                        // One malformed events query must not disable an account. The
                        // catalog check must not hold up results from another calendar.
                        checkedAccount = true
                        group.addTask {
                            if let sources = try? await self.calendars(), !Task.isCancelled { catalogChanged(sources) }
                            return nil
                        }
                    }
                    if batch.failed { complete = false }
                    publish(batch)
                    if let entry = entries.next() { enqueue(entry) }
                }
                return complete
            }
        } catch AccountError.reauthenticationRequired {
            await self.pauseAfterRejection()
            return false
        } catch { return false }
    }

    func abandonEnrollment() async throws {
        try await self.stop(removing: self.attemptedSave)
    }

    func stop(removing: Bool) async throws {
        self.stopped = true
        self.catalog = []
        self.loaded = false
        self.catalogTask?.task.cancel()
        self.refreshTask?.task.cancel()
        await self.api.http.shutdown()
        _ = await self.catalogTask?.task.result
        _ = await self.refreshTask?.task.result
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
