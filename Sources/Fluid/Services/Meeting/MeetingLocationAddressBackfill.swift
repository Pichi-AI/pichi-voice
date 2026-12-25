import Foundation
import Network

/// Looking up the address of a place a recording already holds.
@MainActor
protocol MeetingAddressLooking: AnyObject {
    /// Nil when Apple knows no address there. Throws when asking has to wait: no network,
    /// too many requests or a cancelled lookup.
    func address(latitude: Double, longitude: Double, language: PichiInterfaceLanguage) async throws -> String?
}

/// Calls `online` each time there is a network; the returned object keeps the watch alive.
typealias MeetingNetworkWatch = @MainActor (_ online: @escaping @MainActor () -> Void) -> AnyObject

/// Addresses Pichi could not find at the start of a recording, looked up when there is a network
/// again. The list comes from the retention sweep, which reads the history anyway.
@MainActor
final class MeetingLocationAddressBackfill {
    /// Apple limits how often it answers, so one reason to look asks no more than this.
    static let requestLimit = 20

    private struct Wanted {
        let id: MeetingSessionID
        let ownership: MeetingProfileOwnership?
        let latitude: Double
        let longitude: Double
    }

    private let lookup: any MeetingAddressLooking
    private let watchNetwork: MeetingNetworkWatch
    private let language: @MainActor () -> PichiInterfaceLanguage
    /// The person still wants places looked up and nothing is starting or recording.
    private let isAllowed: @MainActor () -> Bool
    private let save: @MainActor (String, PichiInterfaceLanguage, MeetingSessionID, MeetingProfileOwnership?) async -> Void
    private var wanted: [Wanted] = []
    /// Apple has no address there; not asked again while Pichi runs.
    private var unknown: Set<MeetingSessionID> = []
    private var work: Task<Void, Never>?
    private var runsAgain = false
    private var watch: AnyObject?

    init(
        lookup: any MeetingAddressLooking,
        watchNetwork: @escaping MeetingNetworkWatch,
        language: @escaping @MainActor () -> PichiInterfaceLanguage = { AppLocalization.language },
        isAllowed: @escaping @MainActor () -> Bool,
        save: @escaping @MainActor (String, PichiInterfaceLanguage, MeetingSessionID, MeetingProfileOwnership?) async -> Void
    ) {
        self.lookup = lookup
        self.watchNetwork = watchNetwork
        self.language = language
        self.isAllowed = isAllowed
        self.save = save
    }

    static func systemNetwork(_ online: @escaping @MainActor () -> Void) -> AnyObject {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { path in
            guard path.status == .satisfied else { return }
            Task { @MainActor in online() }
        }
        monitor.start(queue: DispatchQueue(label: "ai.pichi.address-network"))
        return monitor
    }

    /// Takes the recordings that have a position and no address in the interface language. A place
    /// given by another app or typed by the person (`locationName`) is never looked up.
    func consider(_ sessions: [MeetingSession]) {
        self.wanted = sessions.compactMap(self.lacking)
        self.watchAndRun()
    }

    /// A recording that has just ended joins the list, ahead of the older ones.
    func add(_ session: MeetingSession?) {
        if let next = session.flatMap(self.lacking), !self.wanted.contains(where: { $0.id == next.id }) {
            self.wanted.insert(next, at: 0)
        }
        self.watchAndRun()
    }

    /// The recording is deleted: its position is not sent again. A request in progress may be about
    /// it, so it is dropped, and the other recordings are asked about anew.
    func remove(_ id: MeetingSessionID) {
        self.wanted.removeAll { $0.id == id }
        guard let work = self.work else { return }
        work.cancel()
        self.runsAgain = true
    }

    /// The profile is being left or places were turned off: no position waits to be sent.
    func forget() {
        self.wanted = []
        self.interrupt()
    }

    private func lacking(_ session: MeetingSession) -> Wanted? {
        guard session.locationName == nil, let location = session.location, location.address(for: self.language()) == nil,
              !self.unknown.contains(session.id) else { return nil }
        return Wanted(id: session.id, ownership: session.profileOwnership,
                      latitude: location.latitude, longitude: location.longitude)
    }

    private func watchAndRun() {
        guard !self.wanted.isEmpty else { return }
        if self.watch == nil { self.watch = self.watchNetwork { [weak self] in self?.run() } }
        self.run()
    }

    func run() {
        guard !self.wanted.isEmpty, self.isAllowed() else { return }
        guard self.work == nil else {
            self.runsAgain = true
            return
        }
        self.work = Task { @MainActor [weak self] in
            await self?.lookUp()
            guard let self else { return }
            self.work = nil
            if self.runsAgain {
                self.runsAgain = false
                self.run()
            }
        }
    }

    /// A recording is starting: the request in progress is dropped and asked again later.
    func interrupt() {
        self.runsAgain = false
        self.work?.cancel()
    }

    private func lookUp() async {
        var requests = 0
        while requests < Self.requestLimit, !Task.isCancelled, self.isAllowed(), let next = self.wanted.first {
            let language = self.language()
            requests += 1
            let address: String?
            do {
                address = try await self.lookup.address(latitude: next.latitude, longitude: next.longitude, language: language)
            } catch {
                return // No network or too many requests: wait for the next reason to look.
            }
            guard !Task.isCancelled, self.isAllowed() else { return }
            self.wanted.removeAll { $0.id == next.id }
            guard let address else {
                self.unknown.insert(next.id)
                continue
            }
            await self.save(address, language, next.id, next.ownership)
        }
    }
}
