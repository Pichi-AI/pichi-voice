import Combine
import Foundation

extension SettingsStore.Keys {
    static let meetingVideoEnabled = "MeetingVideoEnabled"
}

/// The choice for the next recording of a call, wherever it starts. Kept in memory and only for the profile that made it.
final nonisolated class MeetingNextVideoChoice: @unchecked Sendable {
    static let shared = MeetingNextVideoChoice()

    private let lock = NSLock()
    private var choice: (isOn: Bool, generation: UUID)?

    var value: Bool? {
        get {
            let generation = PrivateProfileStorage.current.generation
            return self.lock.withLock { self.choice?.generation == generation ? self.choice?.isOn : nil }
        }
        set {
            let generation = PrivateProfileStorage.current.generation
            self.lock.withLock { self.choice = newValue.map { ($0, generation) } }
        }
    }
}

extension SettingsStore {
    /// Read when a recording begins without a choice of its own. A consent, so it is not in the settings backup.
    /// A change is newer than the choice for the next recording and replaces it.
    var meetingVideoEnabled: Bool {
        get { self.defaults.bool(forKey: Keys.meetingVideoEnabled) }
        set {
            objectWillChange.send()
            MeetingNextVideoChoice.shared.value = nil
            self.defaults.set(newValue, forKey: Keys.meetingVideoEnabled)
        }
    }

    /// Setting it leaves the general setting alone.
    var nextMeetingHasVideo: Bool {
        get { MeetingNextVideoChoice.shared.value ?? self.meetingVideoEnabled }
        set { objectWillChange.send(); MeetingNextVideoChoice.shared.value = newValue }
    }
}
