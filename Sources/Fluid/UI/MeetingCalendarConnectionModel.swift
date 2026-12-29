import AppKit
import Combine
import Foundation

/// Apple permission and per-profile direct connections are independent. Never turn on
/// the recorder's EventKit setting as a side effect of adding a remote account.
@MainActor
final class MeetingCalendarConnection: ObservableObject {
    static let shared = MeetingCalendarConnection(clients: DirectCalendarClient.configured())
    private static let accountsKey = "MeetingDirectCalendarAccounts.v1"
    private static let pausedKey = "MeetingDirectCalendarPaused.v1"
    private var refreshGeneration = 0
    private var selectionGeneration = 0
    @Published private(set) var access: MeetingCalendarAccess = .notDetermined
    @Published private(set) var calendars: [MeetingCalendarSource] = []
    @Published private(set) var isConnecting = false
    @Published private(set) var hasLoaded = false
    @Published private(set) var accounts: [DirectCalendarAccount] = []
    @Published private(set) var directSources: [UUID: [MeetingCalendarSource]] = [:]
    @Published private(set) var unavailable: Set<UUID> = []
    @Published private(set) var needsSignIn: Set<UUID> = []
    @Published private(set) var revision = 0
    @Published private(set) var connecting: DirectCalendarProvider?
    @Published private(set) var directError: String?

    let clients: [DirectCalendarProvider: DirectCalendarClient]
    private let provider: any MeetingCalendarProviding
    private let settings: SettingsStore
    private let makeBrowser: @MainActor (NSWindow?) -> any AccountBrowserAuthenticating
    private let makeReader: (DirectCalendarAccount, DirectCalendarClient?) -> DirectCalendarReader
    private var readers: [UUID: DirectCalendarReader] = [:]
    private var pending: Task<Void, Never>?
    private var suspended = false

    init(
        provider: any MeetingCalendarProviding = EventKitMeetingCalendarProvider(),
        settings: SettingsStore? = nil,
        clients: [DirectCalendarProvider: DirectCalendarClient] = [:],
        makeBrowser: (@MainActor (NSWindow?) -> any AccountBrowserAuthenticating)? = nil,
        makeReader: ((DirectCalendarAccount, DirectCalendarClient?) -> DirectCalendarReader)? = nil
    ) {
        self.provider = provider
        self.settings = settings ?? .shared
        self.clients = clients
        self.makeBrowser = makeBrowser ?? { window in
            AccountSystemBrowser(presentationAnchor: { [weak window] in
                Self.presentationWindow(from: window)
            })
        }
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

    private var activeAccounts: [DirectCalendarAccount] {
        self.accounts.compactMap { account in
            guard !account.removalPending, !self.needsSignIn.contains(account.id) else { return nil }
            // Keep the saved preference across a cold start or a failed refresh.
            // A successful catalog, including an empty one, limits what can be read or linked.
            guard !account.selection.isEmpty, let sources = self.directSources[account.id] else { return account }
            var available = account
            available.selection.formIntersection(sources.lazy.map(\.id))
            return available
        }
    }

    var selected: Set<String> { Set(self.activeAccounts.flatMap(\.selection)) }

    func connect() async {
        guard !self.suspended, !self.isConnecting else { return }
        let generation = self.profileGeneration
        self.isConnecting = true
        defer { self.isConnecting = false }
        let granted = (try? await self.provider.requestAccess()) ?? false
        guard generation == self.profileGeneration, !self.suspended, !Task.isCancelled else { return }
        self.settings.meetingCalendarEnabled = granted
        self.selectionChanged()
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
        self.selectionChanged()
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
            for account in self.activeAccounts {
                guard let reader = self.readers[account.id] else { continue }
                group.addTask { [weak self] in
                    let sources = try? await reader.calendars()
                    if await reader.needsSignIn { await self?.pause(account.id, reader: reader) }
                    return (account.id, sources)
                }
            }
            for await (id, sources) in group where generation == self.refreshGeneration && !Task.isCancelled && self.readers[id] != nil {
                guard !self.needsSignIn.contains(id) else { continue }
                self.setUnavailable(id, sources == nil)
                if let sources, self.directSources[id] != sources {
                    self.directSources[id] = sources
                    self.selectionChanged()
                }
            }
        }
    }

    func openPrivacySettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars") else { return }
        NSWorkspace.shared.open(url)
    }

    /// A SwiftUI pop-up is a child window. While another app is active both
    /// application-level window references can be nil, including for AX presses.
    static func presentationWindow(from source: NSWindow?) -> NSWindow? {
        func available(_ window: NSWindow) -> Bool {
            window.isVisible && !window.isMiniaturized && window.alphaValue > 0.01
        }
        if let source {
            guard available(source) else { return nil }
            return source
        }
        return NSApp.windows.first { MainWindowIdentity.matches($0) && available($0) }
    }

    func connectDirect(_ provider: DirectCalendarProvider, presenting window: NSWindow? = nil) async {
        guard !self.suspended, self.pending == nil, let client = self.clients[provider] else { return }
        self.directError = nil
        self.connecting = provider
        let number = (self.accounts.filter { $0.provider == provider }.map(\.number).max() ?? 0) + 1
        let account = DirectCalendarAccount(id: UUID(), provider: provider, number: number)
        let reader = self.makeReader(account, client)
        let browser = self.makeBrowser(window)
        let task = Task {
            defer {
                self.pending = nil
                self.connecting = nil
            }
            do {
                let sources = try await reader.connect(browser: browser)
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
                    self.directError = Self.signInMessage(error)
                }
            }
        }
        self.pending = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    static func signInMessage(_ error: Error) -> String {
        if let issue = error as? AccountSystemBrowser.PresentationFailure {
            switch issue {
            case .missingWindow: return "Open the Pichi Voice window before connecting a calendar."
            case .invalidContext: return "Close the calendar window and open it again to sign in."
            case .refused, .browserUnavailable: return "macOS couldn’t open the sign-in window. Check your default browser."
            }
        }
        switch error as? AccountError {
        case .invalidCallback, .invalidState: return "Couldn’t confirm the sign-in response. Start again."
        case .credentialsUnavailable: return "Couldn’t save calendar access in Keychain."
        case .permissionDenied: return "No readable calendars. Check the permissions for this account."
        case .networkUnavailable: return "Calendar service unavailable. Check your connection."
        case .reauthenticationRequired, .invalidToken: return "Calendar sign-in expired. Sign in again."
        default: return "Couldn’t connect. Try again."
        }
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
        let retiring = self.reads.values
        do {
            try await reader.stop(removing: true)
            for read in retiring { await read.worker.value }
            guard !self.suspended, oldGeneration == self.profileGeneration else { return }
            try self.save(self.accounts.filter { $0.id != account.id })
            if self.needsSignIn.remove(account.id) != nil { self.persistPausedAccounts() }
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

    private func pause(_ id: UUID, reader: DirectCalendarReader) {
        guard !self.suspended, self.readers[id] === reader, self.needsSignIn.insert(id).inserted else { return }
        self.directSources[id] = nil
        self.unavailable.insert(id)
        self.persistPausedAccounts()
        // Retire visible suggestions immediately. Other accounts may still have
        // useful results in this same read, so do not cancel their workers.
        self.revision &+= 1
    }

    private func persistPausedAccounts() {
        self.settings.defaults.set(self.needsSignIn.map(\.uuidString).sorted(), forKey: Self.pausedKey)
    }

    private func loadAccounts() {
        guard let data = self.settings.defaults.data(forKey: Self.accountsKey),
              let saved = try? JSONDecoder().decode([DirectCalendarAccount].self, from: data),
              Set(saved.map(\.id)).count == saved.count, saved.allSatisfy({ $0.number > 0 && $0.number < Int.max }) else { return }
        self.accounts = saved
        let paused = Set((self.settings.defaults.stringArray(forKey: Self.pausedKey) ?? []).compactMap(UUID.init(uuidString:)))
        self.needsSignIn = paused.intersection(saved.map(\.id))
        for account in saved {
            if account.removalPending || self.needsSignIn.contains(account.id) { self.unavailable.insert(account.id) }
            self.readers[account.id] = self.makeReader(account, self.clients[account.provider])
        }
    }

    private func save(_ accounts: [DirectCalendarAccount]) throws {
        let data = try JSONEncoder().encode(accounts)
        self.settings.defaults.set(data, forKey: Self.accountsKey)
        guard self.settings.defaults.data(forKey: Self.accountsKey) == data else { throw AccountError.invalidState }
        self.accounts = accounts
        self.selectionChanged()
    }

    private var profileGeneration = UUID()

    func prepareForProfileChange() async {
        self.suspended = true
        self.profileGeneration = UUID()
        self.refreshGeneration &+= 1
        self.selectionChanged()
        self.pending?.cancel()
        self.accounts = []
        self.directSources = [:]
        self.unavailable = []
        self.needsSignIn = []
        self.calendars = []
        self.hasLoaded = false
        let retiring = self.reads.values
        let old = self.readers
        self.readers = [:]
        await self.pending?.value
        for reader in old.values { try? await reader.stop(removing: false) }
        for read in retiring { await read.worker.value }
        self.directError = nil
    }

    func restoreProfile() {
        self.suspended = false
        self.access = self.provider.access()
        self.loadAccounts()
        self.selectionChanged()
    }

    func next(from now: Date, until end: Date) async -> MeetingInviteSummary? {
        let events = await self.invitations(from: now, to: end)
        return MeetingInviteSummary.nextConference(in: events, excluding: self.settings.meetingCalendarDisabledIDs, after: now)
    }

    private nonisolated enum ReadUpdate: Sendable {
        case calendar(UUID?, DirectCalendarReader.Result)
        case catalog(UUID, [MeetingCalendarSource])
        case completed(UUID, Bool)
    }

    /// The UI deadline and the lifetime of the actual work are separate. A synchronous
    /// EventKit call or transport may take time to acknowledge cancellation. Keep it
    /// owned until it returns and join outstanding work when retiring the profile.
    private nonisolated struct Read: Sendable {
        let output: AsyncStream<ReadUpdate>.Continuation
        let worker: Task<Void, Never>

        func cancel() {
            self.output.finish()
            self.worker.cancel()
        }
    }

    private var reads = [UUID: Read]()

    private func selectionChanged() {
        self.selectionGeneration &+= 1
        self.revision &+= 1
        for read in self.reads.values { read.cancel() }
    }

    func invitations(from start: Date, to end: Date, forPrompt: Bool = false, forRecording: Bool = false) async -> [MeetingCalendarEvent] {
        guard !self.suspended, !Task.isCancelled, start < end else { return [] }
        let deadline = ContinuousClock.now.advanced(by: forPrompt ? .seconds(3) : .seconds(15))
        let excluded = self.settings.meetingCalendarDisabledIDs
        let apple = self.appleConnected
        let generation = self.selectionGeneration
        let provider = self.provider
        let sources = self.activeAccounts.filter { !$0.selection.isEmpty }
        guard apple || !sources.isEmpty else { return [] }
        let readers = self.readers
        let id = UUID()
        let (stream, output) = AsyncStream<ReadUpdate>.makeStream()
        let worker = Task { [weak self] in
            await withTaskGroup(of: Void.self) { group in
                if apple {
                    group.addTask(priority: .utility) {
                        guard !Task.isCancelled else { return }
                        let events = provider.events(from: start, to: end, excludingCalendarIDs: excluded, forPrompt: !forRecording)
                        if !Task.isCancelled, ContinuousClock.now < deadline {
                            output.yield(.calendar(nil, .init(events: events)))
                        }
                    }
                }
                for account in sources {
                    guard let reader = readers[account.id] else { continue }
                    group.addTask { [weak self] in
                        let complete = await reader.events(selected: account.selection, from: start, to: end, catalogChanged: { sources in
                            if !Task.isCancelled, ContinuousClock.now < deadline { output.yield(.catalog(account.id, sources)) }
                        }) { batch in
                            if !Task.isCancelled, ContinuousClock.now < deadline { output.yield(.calendar(account.id, batch)) }
                        }
                        if await reader.needsSignIn { await self?.pause(account.id, reader: reader) }
                        if !Task.isCancelled, ContinuousClock.now < deadline { output.yield(.completed(account.id, complete)) }
                    }
                }
            }
            output.finish()
            self?.reads[id] = nil
        }
        let read = Read(output: output, worker: worker)
        self.reads[id] = read
        let timer = Task.detached {
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            read.cancel()
        }
        var batches = [(UUID?, DirectCalendarReader.Result)]()
        var unavailable = Set(sources.map(\.id))
        for await update in stream {
            guard !Task.isCancelled, generation == self.selectionGeneration, !self.suspended else { break }
            switch update {
            case let .calendar(account, batch):
                batches.append((account, batch))
            case let .catalog(account, catalog):
                // A connection check can discover a removed calendar before the
                // settings page refreshes. Preserve results from other providers.
                guard !self.needsSignIn.contains(account), self.directSources[account] != catalog else { continue }
                self.directSources[account] = catalog
                self.revision &+= 1
            case let .completed(account, complete):
                if complete { unavailable.remove(account) }
            }
        }
        timer.cancel()
        read.cancel()
        await timer.value
        guard !Task.isCancelled, self.selectionGeneration == generation, self.appleConnected == apple,
              excluded == self.settings.meetingCalendarDisabledIDs else { return [] }
        for account in sources where !self.needsSignIn.contains(account.id) {
            self.setUnavailable(account.id, unavailable.contains(account.id))
        }
        var events = [MeetingCalendarEvent]()
        var superseded = Set<String>()
        let selected = self.selected
        for (account, batch) in batches {
            if let account, self.needsSignIn.contains(account) { continue }
            events.append(contentsOf: batch.events.filter { account == nil || selected.contains($0.calendarID) })
            superseded.formUnion(batch.superseded)
        }
        return MeetingCalendarSnapshot.merge(events, excluding: excluded, order: self.settings.meetingCalendarOrder, superseded: superseded)
    }
}

extension MeetingCalendarConnection: MeetingRecordingCalendarProviding {
    var recordingCalendarEnabled: Bool {
        !self.suspended && (self.appleConnected || self.activeAccounts.contains { !$0.selection.isEmpty })
    }

    func acceptsRecordingEvent(_ event: MeetingCalendarEvent) -> Bool {
        guard !self.suspended, event.canImport(excluding: self.settings.meetingCalendarDisabledIDs) else { return false }
        if !event.isDirectInvitation { return self.appleConnected }
        return self.activeAccounts.contains { $0.selection.contains(event.calendarID) }
    }

    /// Network reads only run beside active capture. Reprocessing old recordings or
    /// finishing a short call must not send a fresh date range to a remote provider.
    func recordingInvitations(
        from start: Date, to end: Date, finishing: Bool, excluding _: Set<String>, order _: [String]
    ) async -> (events: [MeetingCalendarEvent], order: [String])? {
        guard self.recordingCalendarEnabled, !Task.isCancelled else { return nil }
        let version = self.selectionGeneration
        let disabled = self.settings.meetingCalendarDisabledIDs
        let order = self.settings.meetingCalendarOrder
        // A partial local re-read would resurrect cancelled or moved copies
        // suppressed by a direct source during the call. Keep the live result.
        if finishing, !self.selected.isEmpty { return ([], order) }
        if self.selected.isEmpty {
            guard self.appleConnected else { return nil }
            let local = await self.provider.recordingInvitations(
                from: start, to: end, finishing: finishing, excluding: disabled, order: order
            )
            guard !Task.isCancelled, self.appleConnected, self.selectionGeneration == version,
                  disabled == self.settings.meetingCalendarDisabledIDs else { return nil }
            return local
        }
        let events = await self.invitations(from: start, to: end, forPrompt: true, forRecording: true)
        guard !Task.isCancelled, self.selectionGeneration == version, self.recordingCalendarEnabled,
              disabled == self.settings.meetingCalendarDisabledIDs else { return nil }
        return (events.filter(self.acceptsRecordingEvent), order)
    }
}
