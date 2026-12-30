#if os(macOS)
import Foundation

/// Discovery and an already running call share one optional local transport.
/// No page event selects a recording source or starts a recording.
@MainActor
final class MeetingBrowserSignals: MeetingBrowserSignalListening {
    static let shared = MeetingBrowserSignals()
    nonisolated static let lifetime: TimeInterval = 10

    private struct Entry {
        let pid: Int32
        let signal: MeetingBrowserSignal
        let expires: TimeInterval
        let microphone: MeetingBrowserMuteSample?
    }

    private struct Listener {
        let pid: Int32?
        let activity = MeetingBrowserMuteSample.Activity()
        let notify: (MeetingBrowserMuteSample) -> Void
    }

    private static let keys: Set<String> = [
        "version", "provider", "session", "sequence", "phase", "mute", "sharing", "participants", "activeSpeakers"
    ]
    private let transport: MeetingBrowserTransport?
    private let hostTime: () -> UInt64
    private let now: () -> TimeInterval
    private var entries: [UUID: Entry] = [:]
    private var changed: (() -> Void)?
    private var listeners: [UUID: Listener] = [:]
    private var listening = false
    private var saturatedUntil: TimeInterval = 0

    convenience init() {
        self.init(transport: MeetingBrowserTransport())
    }

    init(transport: MeetingBrowserTransport?, hostTime: @escaping () -> UInt64 = { mach_absolute_time() },
         now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.transport = transport
        self.hostTime = hostTime
        self.now = now
    }

    func start(_ changed: @escaping @MainActor () -> Void) {
        self.changed = changed
        self.listen()
    }

    private func listen() {
        let wasListening = self.listening
        self.listening = true
        self.transport?.start(ifMissing: wasListening) { [weak self] pid, data in self?.receive(pid, data: data) }
    }

    /// Registration can happen after the detector tried to bind a socket.
    /// Retry only for a consumer that is already enabled. Do not take over
    /// an existing listener or interrupt a recording during a setup check.
    func retryRegistrationIfNeeded() {
        if self.listening { self.listen() }
    }

    var hasRecentMeetingSignal: Bool {
        let now = self.now()
        return self.entries.values.contains { $0.expires > now && $0.signal.phase == .connected }
    }

    func stop() {
        self.changed = nil
        self.stopIfUnused()
    }

    private func stopIfUnused() {
        guard self.listeners.isEmpty, self.changed == nil, self.listening else { return }
        self.listening = false
        self.entries.removeAll()
        self.saturatedUntil = 0
        self.transport?.stop()
    }

    /// A selection covering multiple Chrome processes must still identify a
    /// single document, not merely the first browser with an open microphone.
    func observeMicrophone(
        id: UUID, application: MeetingApplicationIdentity?,
        notify: @escaping (MeetingBrowserMuteSample) -> Void
    ) -> MeetingBrowserMuteSample? {
        guard application == nil || application?.bundleIdentifier == "com.google.Chrome" else { return nil }
        let pid = application?.capturesAllInstances == true ? nil : application?.processID
        let listener = Listener(pid: pid, notify: notify)
        self.listeners[id] = listener
        self.listen()
        let now = self.now()
        guard now >= self.saturatedUntil else { return nil }
        let active = self.entries.values.filter {
            $0.expires > now && $0.signal.phase == .connected && (pid == nil || pid == $0.pid)
        }
        guard active.count == 1, var initial = active[0].microphone else { return nil }
        self.updateActivity(now: now, for: [listener])
        initial.activity = listener.activity
        return initial
    }

    func removeMicrophone(id: UUID) {
        self.listeners[id] = nil
        self.stopIfUnused()
    }

    func forget(_ pid: Int32) {
        self.entries = self.entries.filter { $0.value.pid != pid }
        self.updateActivity(now: self.now(), for: self.listeners(for: pid))
    }

    private func listeners(for pid: Int32) -> [Listener] {
        self.listeners.values.filter { $0.pid == nil || $0.pid == pid }
    }

    /// Include every active protocol and the overflow fence. On expiration,
    /// the native observer still requires fresh evidence in its original window.
    private func updateActivity(now: TimeInterval, for listeners: [Listener], muteBegan: Bool = false) {
        guard !listeners.isEmpty else { return }
        let host = self.hostTime()
        for listener in listeners {
            var until = self.saturatedUntil
            var count = 0
            var twoPeople = false
            for entry in self.entries.values where entry.signal.phase == .connected &&
                (listener.pid == nil || listener.pid == entry.pid) {
                until = max(until, entry.expires)
                guard entry.expires > now else { continue }
                count += 1
                twoPeople = entry.microphone?.pinned == true && entry.signal.participants == 2 &&
                    entry.signal.activeSpeakers == 0 && entry.signal.sharing == .inactive
            }
            let remaining = max(0, min(Self.lifetime, until - now))
            let ticks = MeetingMicrophoneMuteMonitor.hostTime(nanoseconds: UInt64(remaining * 1_000_000_000))
            // A mute revokes a queued unmute even if the pinned two-person roster did not change.
            listener.activity.update(until: host &+ ticks, pairStillPossible: !muteBegan && count == 1 && twoPeople && now >= self.saturatedUntil)
        }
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

    func endRestriction() -> MeetingBrowserEndRestriction? {
        let now = self.now()
        guard now >= self.saturatedUntil else { return .ambiguous }
        var found: MeetingBrowserEndRestriction?
        for entry in self.entries.values where entry.expires > now && entry.signal.phase == .connected {
            guard found == nil else { return .ambiguous }
            found = .page(pid: entry.pid, room: entry.signal.room)
        }
        return found
    }

    func ended(_ room: MeetingBrowserSignal.Room, pid: Int32) -> Bool {
        guard let entry = self.entries[room.session] else { return false }
        return entry.pid == pid && entry.expires > self.now() && entry.signal.room == room && entry.signal.phase == .ended
    }

    /// Coalesce heartbeats and counter changes. Reconcile ownership when call
    /// state changes or a new mute can invalidate a shortcut.
    func receive(_ pid: Int32, data: Data) {
        guard self.listening, pid > 1, data.count <= 2048,
              let fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let signal = try? JSONDecoder().decode(MeetingBrowserSignal.self, from: data),
              (1...9_007_199_254_740_991).contains(signal.sequence),
              signal.session.uuid.6 >> 4 == 4, signal.session.uuid.8 >> 6 == 2,
              ["google-meet", "kontur-talk", "microsoft-teams", "zoom", "yandex-telemost"].contains(signal.provider),
              signal.participants.map({ (1...100_000).contains($0) }) ?? true,
              signal.activeSpeakers.map({ (0...64).contains($0) }) ?? true,
              signal.phase == .connected ? signal.mute != .unknown :
                  (signal.mute == .unknown && signal.sharing == .unknown && signal.participants == nil && signal.activeSpeakers == nil)
        else { return }
        let sample: MeetingBrowserMuteSample?
        switch signal.version {
        case 1:
            guard Set(fields.keys) == Self.keys else { return }
            sample = nil
        case 2:
            guard Set(fields.keys) == Self.keys.union(["sampledAtMs", "roomTag", "pinned"]),
                  let value = MeetingBrowserMuteSample(pid: pid, signal: signal, data: data, received: self.hostTime()) else { return }
            sample = value
        default: return
        }
        let now = self.now()
        self.entries = self.entries.filter { $0.value.expires > now }
        let previous = self.entries[signal.session]
        if let previous {
            guard previous.pid == pid, previous.signal.provider == signal.provider,
                  previous.signal.version == signal.version, previous.microphone?.roomTag == sample?.roomTag,
                  previous.signal.sequence < signal.sequence, previous.signal.phase != .ended else { return }
        } else if self.entries.count >= 24 {
            let wasSaturated = self.saturatedUntil > now
            self.saturatedUntil = now + Self.lifetime
            self.updateActivity(now: now, for: Array(self.listeners.values))
            if !wasSaturated { self.changed?() }
            return
        }
        self.entries[signal.session] = Entry(pid: pid, signal: signal, expires: now + Self.lifetime, microphone: sample)
        let listeners = self.listeners(for: pid)
        let muteBegan = signal.mute == .muted && previous?.signal.mute != .muted
        if signal.phase == .connected || previous?.signal.phase == .connected {
            self.updateActivity(now: now, for: listeners, muteBegan: muteBegan)
        }
        if var sample {
            for listener in listeners {
                sample.activity = listener.activity
                sample.unique = now >= self.saturatedUntil && !self.entries.values.contains {
                    (listener.pid == nil || listener.pid == $0.pid) && $0.signal.phase == .connected &&
                        $0.signal.session != signal.session
                }
                listener.notify(sample)
            }
        }
        if previous?.signal.phase != signal.phase || muteBegan {
            self.changed?()
        }
    }
}
#endif
