import SwiftUI

/// Pichi: voice actions in the context menu of the parent's dictionary rows. The rows themselves stay one line
/// per word: clicking a word opens it, and the word is tested there. The page passes the actions only while the
/// private profile is readable.
struct PichiDictionaryRowActions {
    typealias Entry = SettingsStore.CustomDictionaryEntry

    var audioSummary: (Entry) -> DictionarySavedAudioSummary?
    var canRecordPronunciation: Bool
    var recordPronunciation: (Entry) -> Void
    var openRecordings: (Entry) -> Void

    /// One context-menu action for a word.
    struct Command: Identifiable {
        let id: String
        let title: String
        let systemImage: String
        let isEnabled: Bool
        let perform: () -> Void
    }

    func commands(for entry: Entry) -> [Command] {
        var commands = [Command(
            id: "record", title: AppLocalization.text("Record pronunciation"), systemImage: "mic",
            isEnabled: self.canRecordPronunciation, perform: { self.recordPronunciation(entry) }
        )]
        if (self.audioSummary(entry)?.count ?? 0) > 0 {
            commands.append(Command(
                id: "recordings", title: AppLocalization.text("Saved recordings"), systemImage: "waveform",
                isEnabled: true, perform: { self.openRecordings(entry) }
            ))
        }
        return commands
    }

    /// Stands below the last word: it explains rare cases and must not push the words down.
    var privacyNote: some View { PichiDictionaryPrivacyNote() }

    func contextMenuItems(for entry: Entry) -> some View {
        ForEach(self.commands(for: entry)) { command in
            Button(command.title, systemImage: command.systemImage, action: command.perform)
                .disabled(!command.isEnabled)
        }
    }
}

/// Saved replacements leave words that data cleanup hides alone, and changes made during a recording
/// apply from the next recording.
private struct PichiDictionaryPrivacyNote: View {
    @Environment(\.theme) private var theme

    var body: some View {
        Text(AppLocalization.text("Saved replacements do not change words you asked data cleanup to hide and do not apply when they match only part of a hidden phrase. Replacements added or edited during a recording apply from the next recording."))
            .font(self.theme.typography.caption)
            .foregroundStyle(self.theme.palette.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
    }
}
