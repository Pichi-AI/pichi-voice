#if os(macOS)
import Combine
import Foundation

extension SettingsStore.Keys {
    static let meetingZoomOwnNames = "MeetingZoomOwnNames"
}

extension SettingsStore {
    static let maximumMeetingZoomOwnNames = 5

    var meetingZoomOwnNames: [String] {
        self.defaults.stringArray(forKey: Keys.meetingZoomOwnNames) ?? []
    }

    static func meetingZoomNameKey(_ name: String) -> String {
        name.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
    }

    @discardableResult
    func addMeetingZoomOwnName(_ name: String) -> Bool {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let names = self.meetingZoomOwnNames
        guard !name.isEmpty, name.count <= 200, names.count < Self.maximumMeetingZoomOwnNames,
              !names.contains(where: { Self.meetingZoomNameKey($0) == Self.meetingZoomNameKey(name) })
        else { return false }
        objectWillChange.send()
        self.defaults.set(names + [name], forKey: Keys.meetingZoomOwnNames)
        return true
    }

    func removeMeetingZoomOwnName(_ name: String) {
        let names = self.meetingZoomOwnNames.filter { $0 != name }
        objectWillChange.send()
        if names.isEmpty {
            self.defaults.removeObject(forKey: Keys.meetingZoomOwnNames)
        } else {
            self.defaults.set(names, forKey: Keys.meetingZoomOwnNames)
        }
    }
}
#endif
