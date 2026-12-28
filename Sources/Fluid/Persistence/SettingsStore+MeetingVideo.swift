import Combine
import Foundation

extension SettingsStore.Keys {
    static let meetingVideoEnabled = "MeetingVideoEnabled"
}

extension SettingsStore {
    /// Read when a recording begins. A consent, so it is not in the settings backup.
    var meetingVideoEnabled: Bool {
        get { self.defaults.bool(forKey: Keys.meetingVideoEnabled) }
        set { objectWillChange.send(); self.defaults.set(newValue, forKey: Keys.meetingVideoEnabled) }
    }
}
