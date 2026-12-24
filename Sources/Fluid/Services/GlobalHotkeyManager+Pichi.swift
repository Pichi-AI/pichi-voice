import Foundation

extension GlobalHotkeyManager {
    /// One listener serves every window and outlives a change of the private profile. The profile that opens brings
    /// its own shortcuts, and its rebuilt window takes them over from the one that belonged to the last profile.
    func adoptProfile(_ settings: SettingsStore) {
        self.releaseWindowOwner()
        self.updatePrimaryShortcuts(settings.primaryDictationShortcuts)
        self.updatePromptModeShortcut(settings.promptModeHotkeyShortcut)
        self.updatePromptModeShortcutEnabled(settings.promptModeShortcutEnabled)
        self.updatePromptShortcutAssignments(settings.dictationPromptShortcutAssignments())
        self.updateCommandModeShortcut(settings.commandModeHotkeyShortcut)
        self.updateCommandModeShortcutEnabled(settings.commandModeShortcutEnabled)
        self.updateRewriteModeShortcut(settings.rewriteModeHotkeyShortcut)
        self.updateRewriteModeShortcutEnabled(settings.rewriteModeShortcutEnabled)
        self.setHotkeyMode(settings.hotkeyMode)
        self.refreshMouseShortcutTapIfNeeded()
    }
}
