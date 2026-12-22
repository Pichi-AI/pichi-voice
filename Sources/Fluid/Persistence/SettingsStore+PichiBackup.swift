import Foundation

/// Settings people change on the pages that the parent's backup format has no place for. One optional group in
/// the payload keeps the parent's list as it is; a backup without the group leaves these settings alone.
///
/// Left out on purpose: consents (screen, images, location, calendar, Local API, start at login), the interface
/// language, and how long meeting audio is kept, because restoring a shorter period would delete recordings.
struct PichiBackupPreferences: Codable, Equatable {
    var themePreference: SettingsStore.ThemePreference? = nil
    var notchPresentationMode: SettingsStore.NotchPresentationMode? = nil
    var fluidMeetEnabled: Bool? = nil
    var meetingAutoDetectEnabled: Bool? = nil
    var meetingAutoDetectBrowserEnabled: Bool? = nil
    var meetingFollowCallMicrophone: Bool? = nil
}

extension SettingsStore {
    var pichiBackupPreferences: PichiBackupPreferences {
        PichiBackupPreferences(
            themePreference: self.themePreference,
            notchPresentationMode: self.notchPresentationMode,
            fluidMeetEnabled: self.fluidMeetEnabled,
            meetingAutoDetectEnabled: self.meetingAutoDetectEnabled,
            meetingAutoDetectBrowserEnabled: self.meetingAutoDetectBrowserEnabled,
            meetingFollowCallMicrophone: self.meetingFollowCallMicrophone
        )
    }

    func restorePichiPreferences(
        from preferences: PichiBackupPreferences?,
        meetingIsActive: @autoclosure @MainActor () -> Bool = AppServices.shared.hasActiveMeetingSessionActivity
    ) {
        guard let preferences else { return }
        if let theme = preferences.themePreference { self.themePreference = theme }
        if let mode = preferences.notchPresentationMode { self.notchPresentationMode = mode }
        // The switch on the page does not turn meetings off under a running one either.
        if let enabled = preferences.fluidMeetEnabled, enabled || !meetingIsActive() { self.fluidMeetEnabled = enabled }
        if let enabled = preferences.meetingAutoDetectEnabled { self.meetingAutoDetectEnabled = enabled }
        if let enabled = preferences.meetingAutoDetectBrowserEnabled { self.meetingAutoDetectBrowserEnabled = enabled }
        if let follows = preferences.meetingFollowCallMicrophone { self.meetingFollowCallMicrophone = follows }
    }
}
