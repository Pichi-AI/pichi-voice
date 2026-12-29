import AppKit
import Combine
import Foundation

/// Apple permission and per-profile direct connections are independent. Never turn on
/// the recorder's EventKit setting as a side effect of adding a remote account.
@MainActor
final class MeetingCalendarConnection: ObservableObject {
    static let shared = MeetingCalendarConnection(clients: DirectCalendarClient.configured())
    private static let accountsKey = "MeetingDirectCalendarAccounts.v1"
    private var refreshGeneration = 0
    @Published private(set) var access: MeetingCalendarAccess = .notDetermined
    @Published private(set) var calendars: [MeetingCalendarSource] = []
    @Published private(set) var isConnecting = false
    @Published private(set) var hasLoaded = false
    @Published private(set) var accounts: [DirectCalendarAccount] = []
    @Published private(set) var directSources: [UUID: [MeetingCalendarSource]] = [:]
    @Published private(set) var unavailable: Set<UUID> = []
    @Published private(set) var revision = 0
    @Published private(set) var connecting: DirectCalendarProvider?
    @Published private(set) var directError: String?

    let clients: [DirectCalendarProvider: DirectCalendarClient]
    private let provider: any MeetingCalendarProviding
    private let settings: SettingsStore
    private let browser: any AccountBrowserAuthenticating
    private let makeReader: (DirectCalendarAccount, DirectCalendarClient?) -> DirectCalendarReader
    private var readers: [UUID: DirectCalendarReader] = [:]
    private var pending: Task<Void, Never>?
    private var suspended = false

    init(
        provider: any MeetingCalendarProviding = EventKitMeetingCalendarProvider(),
        settings: SettingsStore? = nil,
        clients: [DirectCalendarProvider: DirectCalendarClient] = [:],
        browser: (any AccountBrowserAuthenticating)? = nil,
        makeReader: ((DirectCalendarAccount, DirectCalendarClient?) -> DirectCalendarReader)? = nil
    ) {
        self.provider = provider
        self.settings = settings ?? .shared
        self.clients = clients
        self.browser = browser ?? AccountSystemBrowser()
        self.makeReader = makeReader ?? { account, client in
            let service = PrivateProfileStorage.current.credentialService
            let vault = DirectCalendarKeychain(service: service, account: account.id)
            return DirectCalendarReader(account: account, client: client, credentials: vault, http: AccountHTTPClient())
        }
        self.access = provider.access()
        self.loadAccounts()
    }

    var appleConnected: Bool {
        !self.suspended && self.settings.meetingCalendarEnabled && self.access == .granted
    }

    var isConnected: Bool { self.appleConnected || !self.accounts.isEmpty }

    var sources: [MeetingCalendarSource] {
        (self.appleConnected ? self.calendars : []) + self.accounts.flatMap { self.directSources[$0.id] ?? [] }
    }

    var selected: Set<String> { Set(self.accounts.flatMap(\.selection)) }

    func connect() async {
        guard !self.suspended, !self.isConnecting else { return }
        let generation = self.profileGeneration
        self.isConnecting = true
        defer { self.isConnecting = false }
        let granted = (try? await self.provider.requestAccess()) ?? false
        guard generation == self.profileGeneration, !self.suspended, !Task.isCancelled else { return }
        self.settings.meetingCalendarEnabled = granted
        self.revision &+= 1
        await self.refresh()
    }

    var isBlockedByPermission: Bool {
        self.settings.meetingCalendarEnabled && self.access == .denied
    }

    func disconnect() {
        self.refreshGeneration &+= 1
        self.calendars = []
        self.settings.meetingCalendarEnabled = false
        self.settings.meetingCalendarPromptDismissed = false
        self.revision &+= 1
    }

    func refresh() async {
        guard !self.suspended else { return }
        self.refreshGeneration &+= 1
        let generation = self.refreshGeneration
        let provider = self.provider
        let includeApple = self.settings.meetingCalendarEnabled
        let snapshot = await Task.detached(priority: .utility) {
            (provider.access(), includeApple ? provider.calendars() : [])
        }.value
        guard generation == self.refreshGeneration else { return }
        if self.access != snapshot.0 { self.access = snapshot.0 }
        if self.calendars != snapshot.1 { self.calendars = snapshot.1 }
        if !self.hasLoaded { self.hasLoaded = true }
        await withTaskGroup(of: (UUID, [MeetingCalendarSource]?).self) { group in
            for (id, reader) in self.readers {
                group.addTask { (id, try? await reader.calendars()) }
            }
            for await (id, sources) in group where generation == self.refreshGeneration && !Task.isCancelled && self.readers[id] != nil {
                self.setUnavailable(id, sources == nil)
                if let sources, self.directSources[id] != sources {
                    self.directSources[id] = sources
                    self.revision &+= 1
                }
            }
        }
    }

    func openPrivacySettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars") else { return }
        NSWorkspace.shared.open(url)
    }

    func connectDirect(_ provider: DirectCalendarProvider) async {
        guard !self.suspended, self.pending == nil, let client = self.clients[provider] else { return }
        self.directError = nil
        self.connecting = provider
        let number = (self.accounts.filter { $0.provider == provider }.map(\.number).max() ?? 0) + 1
        let account = DirectCalendarAccount(id: UUID(), provider: provider, number: number)
        let reader = self.makeReader(account, client)
        let task = Task {
            defer {
                self.pending = nil
                self.connecting = nil
            }
            do {
                let sources = try await reader.connect(browser: self.browser)
                try Task.checkCancellation()
                guard !self.suspended else { throw CancellationError() }
                try self.save(self.accounts + [account])
                self.readers[account.id] = reader
                self.directSources[account.id] = sources
            } catch {
                do { try await reader.abandonEnrollment() } catch {
                    self.directError = "Couldn’t remove calendar access from Keychain."
                    return
                }
                if !Task.isCancelled, !(error is CancellationError), error as? AccountError != .cancelled {
                    self.directError = "Couldn’t connect. Try again."
                }
            }
        }
        self.pending = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    func cancelConnection() {
        self.pending?.cancel()
    }

    func disconnectDirect(_ account: DirectCalendarAccount) async {
        guard !self.suspended, let reader = self.readers.removeValue(forKey: account.id) else { return }
        self.directError = nil
        // Disarm the slot before touching Keychain. A crash, a locked Keychain or
        // a profile switch during removal must never reactivate the connection.
        var paused = self.accounts
        guard let index = paused.firstIndex(where: { $0.id == account.id }) else { return }
        paused[index].selection = []
        paused[index].removalPending = true
        do { try self.save(paused) } catch {
            self.readers[account.id] = reader
            self.directError = "Couldn’t save calendar selection."
            return
        }
        self.directSources[account.id] = nil
        self.unavailable.remove(account.id)
        let oldGeneration = self.profileGeneration
        do {
            try await reader.stop(removing: true)
            guard !self.suspended, oldGeneration == self.profileGeneration else { return }
            try self.save(self.accounts.filter { $0.id != account.id })
            self.settings.meetingCalendarPromptDismissed = false
        } catch {
            guard !self.suspended, oldGeneration == self.profileGeneration else { return }
            self.readers[account.id] = reader
            self.unavailable.insert(account.id)
            self.directError = "Couldn’t remove calendar access from Keychain."
        }
    }

    func isEnabled(_ id: String) -> Bool {
        if id.hasPrefix("direct.") { return self.selected.contains(id) }
        return !self.settings.meetingCalendarDisabledIDs.contains(id)
    }

    func setEnabled(_ enabled: Bool, for id: String) {
        guard !self.suspended else { return }
        if id.hasPrefix("direct.") {
            var changed = self.accounts
            guard let index = changed.firstIndex(where: { self.directSources[$0.id]?.contains { $0.id == id } == true }) else { return }
            if enabled { changed[index].selection.insert(id) } else { changed[index].selection.remove(id) }
            do { try self.save(changed) } catch { self.directError = "Couldn’t save calendar selection." }
        } else {
            var disabled = self.settings.meetingCalendarDisabledIDs
            if enabled { disabled.remove(id) } else { disabled.insert(id) }
            self.settings.meetingCalendarDisabledIDs = disabled
        }
    }

    private func setUnavailable(_ id: UUID, _ failed: Bool) {
        guard self.unavailable.contains(id) != failed else { return }
        if failed { self.unavailable.insert(id) } else { self.unavailable.remove(id) }
    }

    private func loadAccounts() {
        guard let data = self.settings.defaults.data(forKey: Self.accountsKey),
              let saved = try? JSONDecoder().decode([DirectCalendarAccount].self, from: data),
              Set(saved.map(\.id)).count == saved.count, saved.allSatisfy({ $0.number > 0 && $0.number < Int.max }) else { return }
        self.accounts = saved
        for account in saved {
            if account.removalPending { self.unavailable.insert(account.id) }
            self.readers[account.id] = self.makeReader(account, self.clients[account.provider])
        }
    }

    private func save(_ accounts: [DirectCalendarAccount]) throws {
        let data = try JSONEncoder().encode(accounts)
        self.settings.defaults.set(data, forKey: Self.accountsKey)
        guard self.settings.defaults.data(forKey: Self.accountsKey) == data else { throw AccountError.invalidState }
        self.accounts = accounts
        self.revision &+= 1
    }

    private var profileGeneration = UUID()

    func prepareForProfileChange() async {
        self.suspended = true
        self.profileGeneration = UUID()
        self.refreshGeneration &+= 1
        self.revision &+= 1
        self.pending?.cancel()
        self.accounts = []
        self.directSources = [:]
        self.unavailable = []
        self.calendars = []
        self.hasLoaded = false
        let old = self.readers
        self.readers = [:]
        await self.pending?.value
        for reader in old.values { try? await reader.stop(removing: false) }
        self.directError = nil
    }

    func restoreProfile() {
        self.suspended = false
        self.access = self.provider.access()
        self.loadAccounts()
        self.revision &+= 1
    }

    func next(from now: Date, until end: Date) async -> MeetingInviteSummary? {
        let events = await self.invitations(from: now, to: end)
        return MeetingInviteSummary.nextConference(in: events, excluding: self.settings.meetingCalendarDisabledIDs, after: now)
    }

    /// Both the home page and the call prompt use this path. A failed or slow account
    /// must not erase good results. Selection changes invalidate a read already in flight.
    func invitations(from start: Date, to end: Date, forPrompt: Bool = false) async -> [MeetingCalendarEvent] {
        guard !self.suspended, start < end else { return [] }
        let excluded = self.settings.meetingCalendarDisabledIDs
        let apple = self.appleConnected
        let generation = self.revision
        let provider = self.provider
        var events = [MeetingCalendarEvent]()
        var superseded = Set<String>()
        await withTaskGroup(of: (UUID?, DirectCalendarReader.Result)?.self) { group in
            var waiting = Set<UUID>()
            if apple {
                group.addTask(priority: .utility) {
                    let results = provider.events(from: start, to: end, excludingCalendarIDs: excluded, forPrompt: true)
                    return (nil, .init(events: results))
                }
            }
            for account in self.accounts where !account.selection.isEmpty && !account.removalPending {
                guard let reader = self.readers[account.id] else { continue }
                waiting.insert(account.id)
                group.addTask { (account.id, await reader.events(selected: account.selection, from: start, to: end)) }
            }
            var remaining = waiting.count + (apple ? 1 : 0)
            guard remaining > 0 else { return }
            group.addTask {
                try? await Task.sleep(for: .seconds(forPrompt ? 3 : 15))
                return nil
            }
            defer { group.cancelAll() }
            for await item in group {
                guard !Task.isCancelled, generation == self.revision, !self.suspended else { group.cancelAll(); break }
                guard let (id, batch) = item else {
                    for account in waiting { self.setUnavailable(account, true) }
                    break
                }
                if let id {
                    waiting.remove(id)
                    self.setUnavailable(id, batch.failed)
                }
                events.append(contentsOf: batch.events)
                superseded.formUnion(batch.superseded)
                remaining -= 1
                if remaining == 0 { break }
            }
        }
        guard !Task.isCancelled, self.revision == generation, self.appleConnected == apple,
              excluded == self.settings.meetingCalendarDisabledIDs else { return [] }
        return MeetingCalendarSnapshot.merge(events, excluding: excluded, order: self.settings.meetingCalendarOrder, superseded: superseded)
    }
}
