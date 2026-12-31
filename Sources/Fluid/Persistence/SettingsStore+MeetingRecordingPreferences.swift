import Foundation
import Combine

extension SettingsStore {
    /// Applies to the next recording. Existing installations keep following the call microphone.
    var meetingFollowCallMicrophone: Bool {
        get { self.defaults.object(forKey: Keys.meetingFollowCallMicrophone) as? Bool ?? true }
        set {
            objectWillChange.send()
            self.defaults.set(newValue, forKey: Keys.meetingFollowCallMicrophone)
        }
    }

    #if os(macOS)
    var meetingUseCallSpeakerNames: Bool {
        get { self.defaults.bool(forKey: Keys.meetingUseCallSpeakerNames) }
        set { objectWillChange.send(); self.defaults.set(newValue, forKey: Keys.meetingUseCallSpeakerNames) }
    }

    /// What other people see the user called in calls, as typed: several names are separated by a semicolon.
    var meetingCallOwnNames: String {
        get { self.defaults.string(forKey: Keys.meetingCallOwnNames) ?? "" }
        set { objectWillChange.send(); self.defaults.set(newValue, forKey: Keys.meetingCallOwnNames) }
    }

    static func callOwnNames(in text: String) -> [String] {
        text.split(separator: ";").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter(MeetingCallSpeakerTimeline.validName).prefix(5).map(\.self)
    }

    func applyCallObservation(to configuration: inout MeetingCaptureConfiguration) {
        configuration.followCallMicrophone = self.meetingFollowCallMicrophone
        configuration.useCallSpeakerNames = self.meetingUseCallSpeakerNames
        configuration.callOwnNames = self.meetingUseCallSpeakerNames ? Self.callOwnNames(in: self.meetingCallOwnNames) : nil
    }
    #endif

    /// Profile-scoped future-capture policy. Existing manifests retain their own immutable requirement.
    var meetingEncryptLocalRecordings: Bool {
        get { self.defaults.bool(forKey: Keys.meetingEncryptLocalRecordings) }
        set { objectWillChange.send(); self.defaults.set(newValue, forKey: Keys.meetingEncryptLocalRecordings) }
    }

    var meetingSaveAudio: Bool {
        get { self.defaults.object(forKey: Keys.meetingSaveAudio) as? Bool ?? true }
        set { objectWillChange.send(); self.defaults.set(newValue, forKey: Keys.meetingSaveAudio) }
    }

    var meetingMaskSavedVoices: Bool {
        get { self.defaults.bool(forKey: Keys.meetingMaskSavedVoices) }
        set { objectWillChange.send(); self.defaults.set(newValue, forKey: Keys.meetingMaskSavedVoices) }
    }

    /// Optional metadata requires an explicit choice, independent of the OS permission.
    var meetingLocationEnabled: Bool {
        get { self.defaults.bool(forKey: Keys.meetingLocationEnabled) }
        set { objectWillChange.send(); self.defaults.set(newValue, forKey: Keys.meetingLocationEnabled) }
    }

    #if os(macOS)
    /// Every recording identifies its participants, and no page offers to turn that off. A stored "off" does not count:
    /// nobody could see it or turn it back on. The phone clears such a value in `migrateMobileSetup`.
    var meetingSpeakerLabelsEnabled: Bool { true }
    #else
    var meetingSpeakerLabelsEnabled: Bool {
        get { self.defaults.object(forKey: Keys.meetingSpeakerLabelsEnabled) as? Bool ?? true }
        set { objectWillChange.send(); self.defaults.set(newValue, forKey: Keys.meetingSpeakerLabelsEnabled) }
    }
    #endif

    /// New recordings share one live processing policy. The setter retains the legacy
    /// preference storage contract for imports and older clients; it cannot select an offline
    /// path for a new capture. Encoded sessions retain their own immutable processing mode.
    var meetingSpeakerProcessingMode: MeetingSpeakerProcessingMode {
        get { self.meetingSpeakerProcessingMode(for: .inRoom) }
        set { objectWillChange.send(); self.defaults.set(newValue.rawValue, forKey: Keys.meetingSpeakerProcessingMode) }
    }

    /// Processing behavior belongs to the meeting, independently of its selected speech model.
    /// Capability/language validation must reject unsupported requests before capture, rather
    /// than silently record for a full post-Stop pass. Old manifests and retry pins are untouched.
    func meetingSpeakerProcessingMode(for mode: MeetingCaptureMode) -> MeetingSpeakerProcessingMode {
        .streaming
    }

    /// Freeze the current recording policy when a platform has resolved its sources.
    /// Capture admission owns encryption requirements; applying preferences must preserve
    /// that explicit requirement as well as the selected sources and backend override.
    func applyingMeetingRecordingPreferences(to configuration: MeetingCaptureConfiguration) -> MeetingCaptureConfiguration {
        var configured = configuration
        configured.audioStorageMode = self.meetingSaveAudio ? .retainedFiles : .memoryOnly
        configured.speakerLabelsEnabled = self.meetingSpeakerLabelsEnabled
        configured.speakerProcessingMode = self.meetingSpeakerProcessingMode(for: configuration.mode) == .streaming
            ? .streaming : nil
        configured.piiRedactionEnabled = self.meetingPIIRedactionEnabled
        return configured
    }

    var meetingPIIRedactionEnabled: Bool {
        get { self.defaults.bool(forKey: Keys.meetingPIIRedactionEnabled) }
        set { objectWillChange.send(); self.defaults.set(newValue, forKey: Keys.meetingPIIRedactionEnabled) }
    }
}

extension Notification.Name {
    static let meetingRecordingSourceChoiceDidChange = Notification.Name("MeetingRecordingSourceChoiceDidChange")
}
