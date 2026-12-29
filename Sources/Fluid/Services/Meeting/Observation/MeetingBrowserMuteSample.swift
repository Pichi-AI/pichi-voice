#if os(macOS)
import CryptoKit
import Foundation

/// An optional, per-document observation. This is not permission to record or
/// a source selection. A room tag only correlates two local observations.
nonisolated struct MeetingBrowserMuteSample: Sendable {
    private static let unmuteLifetime: TimeInterval = 0.6

    private struct Envelope: Decodable {
        let sampledAtMs: Int64
        let roomTag: String
        let pinned: Bool
    }

    let pid: Int32
    let signal: MeetingBrowserSignal
    let sampledAt: UInt64
    let receivedAt: UInt64
    let roomTag: String
    let pinned: Bool
    var unique = true
    var activity: Activity? {
        didSet { self.pairRevision = self.activity?.pairRevision }
    }
    private var pairRevision: UInt64?

    /// A transient competitor or overflow invalidates the sample even if it
    /// disappears before the observer queue or an asynchronous tile read catches up.
    var currentPairRevision: UInt64? {
        guard self.unique, let activity, let pairRevision, activity.pairRevision == pairRevision else { return nil }
        return pairRevision
    }

    /// The listener stamps every v2 sample, including unpinned calls without a roster.
    func canUnmute(at time: UInt64) -> Bool {
        self.signal.phase == .connected && self.signal.mute == .unmuted &&
            MeetingMicrophoneMuteMonitor.elapsed(since: self.sampledAt, until: time) < Self.unmuteLifetime &&
            self.currentPairRevision != nil
    }

    /// The observer runs off the main actor. A v2 sample's original uniqueness
    /// cannot describe v1 calls or overflow reported after that sample arrived.
    /// Share a deadline and a change counter, never a page address or roster.
    final nonisolated class Activity: @unchecked Sendable {
        private let lock = NSLock()
        private var busyUntil: UInt64 = 0

        private var revision: UInt64 = 0
        var pairRevision: UInt64 { self.lock.withLock { self.revision } }

        func update(until deadline: UInt64, pairStillPossible: Bool) {
            self.lock.withLock {
                self.busyUntil = deadline
                if !pairStillPossible { self.revision &+= 1 }
            }
        }
        func isQuiet(at time: UInt64) -> Bool { self.lock.withLock { time >= self.busyUntil } }
    }

    init?(pid: Int32, signal: MeetingBrowserSignal, data: Data, now: Date = Date(), received: UInt64 = mach_absolute_time()) {
        guard signal.version == 2, ["google-meet", "yandex-telemost", "kontur-talk"].contains(signal.provider),
              let body = try? JSONDecoder().decode(Envelope.self, from: data),
              body.roomTag.utf8.count == 64, body.roomTag.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { return nil }
        let age = now.timeIntervalSince1970 * 1_000 - Double(body.sampledAtMs)
        // Use the local clock for admission. The page timestamp can only move
        // the safety boundary earlier or disqualify a delayed positive.
        guard age >= -2, age < 10_000, signal.mute != .unmuted || age < Self.unmuteLifetime * 1_000 else { return nil }
        let elapsed = MeetingMicrophoneMuteMonitor.hostTime(nanoseconds: UInt64(max(0, age) * 1_000_000))
        guard elapsed < received else { return nil }
        self.pid = pid
        self.signal = signal
        self.receivedAt = received
        self.sampledAt = received - elapsed
        self.roomTag = body.roomTag
        self.pinned = body.pinned
    }

    func samePage(as other: Self) -> Bool {
        self.pid == other.pid && self.signal.session == other.signal.session &&
            self.signal.provider == other.signal.provider && self.roomTag == other.roomTag
    }

    /// Use the same canonical identity as calendar matching. No URL, title,
    /// password, participant name or join token crosses the native transport.
    func matches(_ application: MeetingApplicationIdentity?, moduleID: String?, document: String?) -> Bool {
        application?.bundleIdentifier == "com.google.Chrome" && application?.processID == self.pid &&
            moduleID == self.signal.provider && self.signal.roomTag == self.roomTag && self.signal.room.matches(document: document) == true
    }
}

extension MeetingBrowserSignal.Room {
    /// An absent tag or an unrecognized address does not establish a different room.
    nonisolated func matches(document: String?) -> Bool? {
        guard let tag, let document, let url = URL(string: document),
              let link = MeetingCallLink.invitationLink(url), let room = link.room,
              (link.service == .googleMeet && self.provider == "google-meet") ||
              (link.service == .yandexTelemost && self.provider == "yandex-telemost") ||
              (link.service == .konturTalk && self.provider == "kontur-talk")
        else { return nil }
        let input = [self.session.uuidString.lowercased(), self.provider, room].joined(separator: "\n")
        let hash = SHA256.hash(data: Data(input.utf8))
        return hash.map { String(format: "%02x", $0) }.joined() == tag
    }
}
#endif
