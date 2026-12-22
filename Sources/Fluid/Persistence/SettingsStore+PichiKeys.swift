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
    static let meetingFollowCallMicrophone = "MeetingFollowCallMicrophone"
    static let localAPIEnabled = "LocalAPIEnabled"
    static let automaticUpdateDownloads = SettingsStore.UpdateKeys.automaticUpdateDownloads
    static let editModeScreenContextRevision = "EditModeScreenContextRevision"
    static let dictionaryCorrectionArchiveEnabled = "DictionaryCorrectionArchiveEnabled"
    static let commandModeImageSharing = "CommandModeImageSharing"
    /// Pichi Voice 0.5.3 and earlier. Read only: `spokenSendWait` replaced it.
    static let spokenSendImmediatelyEnabled = "SpokenSendImmediatelyEnabled"
}

extension SettingsStore.UpdateKeys {
    static let automaticUpdateDownloads = "AutomaticUpdateDownloads"
}
