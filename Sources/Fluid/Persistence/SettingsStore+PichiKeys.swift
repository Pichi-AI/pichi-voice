import Foundation

extension SettingsStore.Keys {
    static let fillerWordDefaultsMigrationV2 = "FillerWordDefaultsMigrationV2"
    static let fillerWordDefaultsMigrationV1 = "FillerWordDefaultsMigrationV1"
    static let meetingSaveAudio = "MeetingSaveAudio"
    static let meetingMaskSavedVoices = "MeetingMaskSavedVoices"
    static let meetingEncryptLocalRecordings = "MeetingEncryptLocalRecordings"
    static let meetingLocationEnabled = "MeetingLocationEnabled"
    static let meetingSpeakerLabelsEnabled = "MeetingSpeakerLabelsEnabled"
    static let meetingSpeakerProcessingMode = "MeetingSpeakerProcessingMode"
    static let meetingPIIRedactionEnabled = "MeetingPIIRedactionEnabled"
    static let meetingUseCallSpeakerNames = "MeetingUseCallSpeakerNames"
    static let meetingCallOwnNames = "MeetingCallOwnNames"
    static let meetingFollowCallMicrophone = "MeetingFollowCallMicrophone"
    static let localAPIEnabled = "LocalAPIEnabled"
    static let automaticUpdateDownloads = SettingsStore.UpdateKeys.automaticUpdateDownloads
    static let editModeScreenContextRevision = "EditModeScreenContextRevision"
    static let dictionaryCorrectionArchiveEnabled = "DictionaryCorrectionArchiveEnabled"
    static let commandModeImageSharing = "CommandModeImageSharing"
    /// Pichi Voice 0.5.3 and earlier. Read once by `migrateSpokenSendImmediatelyIfNeeded`, then removed.
    static let spokenSendImmediatelyEnabled = "SpokenSendImmediatelyEnabled"
}

extension SettingsStore.UpdateKeys {
    static let automaticUpdateDownloads = "AutomaticUpdateDownloads"
}

extension SettingsStore {
    /// With "Send Immediately" off, 0.5.3 sent only after a manual stop. Spoken Send now always sends by itself,
    /// and a sent message cannot be taken back, so it starts switched off. Runs once: a later choice stays.
    static func migrateSpokenSendImmediatelyIfNeeded(defaults: UserDefaults) {
        guard let sendsImmediately = defaults.object(forKey: Keys.spokenSendImmediatelyEnabled) as? Bool else { return }
        if !sendsImmediately, defaults.bool(forKey: Keys.spokenSendEnabled) {
            defaults.set(false, forKey: Keys.spokenSendEnabled)
        }
        defaults.removeObject(forKey: Keys.spokenSendImmediatelyEnabled)
    }
}
