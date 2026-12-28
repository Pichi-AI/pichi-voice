#if os(macOS)
import Foundation

/// A page can suggest that we recheck the browser process. It cannot select a
/// capture window, grant microphone admission or bind a URL to a calendar event.
@MainActor
final class MeetingBrowserSignals: MeetingBrowserSignalListening {
    private struct Entry {
        let pid: Int32
        let signal: MeetingBrowserSignal
        let expires: TimeInterval
    }

    private static let keys: Set<String> = [
        "version", "provider", "session", "sequence", "phase", "mute", "sharing", "participants", "activeSpeakers"
    ]
    private let transport: MeetingBrowserTransport?
    private let now: () -> TimeInterval
    private var entries: [UUID: Entry] = [:]
    private var changed: (() -> Void)?
    private var saturatedUntil: TimeInterval = 0

    convenience init() {
        self.init(transport: MeetingBrowserTransport())
    }

    init(transport: MeetingBrowserTransport?, now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.transport = transport
        self.now = now
    }

    func start(_ changed: @escaping @MainActor () -> Void) {
        self.changed = changed
        self.transport?.start { [weak self] pid, data in self?.receive(pid, data: data) }
    }

    func stop() {
        self.changed = nil
        self.entries.removeAll()
        self.saturatedUntil = 0
        self.transport?.stop()
    }

    func forget(_ pid: Int32) {
        self.entries = self.entries.filter { $0.value.pid != pid }
    }

    func evidence(for pid: Int32) -> MeetingBrowserEvidence {
        let now = self.now()
        guard now >= self.saturatedUntil else { return .ambiguous }
        var found: MeetingBrowserSignal?
        for row in self.entries.values where row.pid == pid && row.expires > now && row.signal.phase == .connected {
            guard found == nil else { return .ambiguous }
            found = row.signal
        }
        return found.map(MeetingBrowserEvidence.connected) ?? .absent
    }

    func ended(_ key: String, pid: Int32) -> Bool {
        let now = self.now()
        return self.entries.values.contains {
            $0.pid == pid && $0.expires > now && $0.signal.key == key && $0.signal.phase == .ended
        }
    }

    /// Coalesce heartbeats and counter changes. Reconcile ownership when call
    /// state changes or a new mute can invalidate a shortcut.
    func receive(_ pid: Int32, data: Data) {
        guard let changed, pid > 1, data.count <= 2048,
              let fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(fields.keys) == Self.keys,
              let signal = try? JSONDecoder().decode(MeetingBrowserSignal.self, from: data),
              signal.version == 1, (1...9_007_199_254_740_991).contains(signal.sequence),
              signal.session.uuid.6 >> 4 == 4, signal.session.uuid.8 >> 6 == 2,
              ["google-meet", "kontur-talk", "microsoft-teams", "zoom", "yandex-telemost"].contains(signal.provider),
              signal.participants.map({ (1...100_000).contains($0) }) ?? true,
              signal.activeSpeakers.map({ (0...64).contains($0) }) ?? true,
              signal.phase == .connected ? signal.mute != .unknown :
                  (signal.mute == .unknown && signal.sharing == .unknown && signal.participants == nil && signal.activeSpeakers == nil)
        else { return }
        let now = self.now()
        self.entries = self.entries.filter { $0.value.expires > now }
        let previous = self.entries[signal.session]
        if let previous {
            guard previous.pid == pid, previous.signal.provider == signal.provider,
                  previous.signal.sequence < signal.sequence, previous.signal.phase != .ended else { return }
        } else if self.entries.count >= 24 {
            let wasSaturated = self.saturatedUntil > now
            self.saturatedUntil = now + 10
            if !wasSaturated { changed() }
            return
        }
        self.entries[signal.session] = Entry(pid: pid, signal: signal, expires: now + 10)
        if previous?.signal.phase != signal.phase || (signal.mute == .muted && previous?.signal.mute != .muted) {
            changed()
        }
    }
}
#endif
