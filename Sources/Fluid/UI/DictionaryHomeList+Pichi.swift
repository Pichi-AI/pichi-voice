import SwiftUI

/// Pichi: per-word voice details and actions on the parent's dictionary rows. The page passes
/// them only while the private profile is readable, so a concealed profile shows the parent's rows.
struct PichiDictionaryRowActions {
    typealias Entry = SettingsStore.CustomDictionaryEntry

    var audioSummary: (Entry) -> DictionarySavedAudioSummary?
    var isTestDisabled: Bool
    var canRecordPronunciation: Bool
    var test: (Entry) -> Void
    var recordPronunciation: (Entry) -> Void
    var openRecordings: (Entry) -> Void

    enum Part: Hashable { case privacyNote, spellings, recordings, test }
    #if DEBUG
    /// Measures the rendered details in `layoutSpace`, without the dictionary page and its services.
    var onLayout: ((Part, UUID?, CGRect) -> Void)? = nil
    static let layoutSpace = "PichiDictionaryRowActions.layout"
    #endif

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

    var privacyNote: some View {
        PichiDictionaryPrivacyNote().pichiDictionaryLayout(self, part: .privacyNote, entry: nil)
    }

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

/// The saved spellings, recordings count and Test word under one dictionary row.
struct PichiDictionaryRowDetails: View {
    let entry: SettingsStore.CustomDictionaryEntry
    let actions: PichiDictionaryRowActions
    @Environment(\.theme) private var theme

    /// The parent's row names two spellings and cuts one wider than 92 points. Only then the full list stands below it.
    static func showsTriggers(of entry: SettingsStore.CustomDictionaryEntry) -> Bool {
        let font = NSFont.fluidSystemFont(ofSize: 12)
        return entry.triggers.count > 2 || entry.triggers.contains { ($0 as NSString).size(withAttributes: [.font: font]).width > 92 }
    }

    var body: some View {
        let summary = self.actions.audioSummary(self.entry)
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xs) {
            DictionarySavedSpellingsView(entry: self.entry, heardVariants: summary?.heardVariants ?? [], showsTriggers: Self.showsTriggers(of: self.entry))
                .pichiDictionaryLayout(self.actions, part: .spellings, entry: self.entry.id)
            HStack(spacing: self.theme.metrics.spacing.sm) {
                if let summary, summary.count > 0 {
                    DictionarySavedAudioSummaryView(summary: summary, onManage: { self.actions.openRecordings(self.entry) })
                        .pichiDictionaryLayout(self.actions, part: .recordings, entry: self.entry.id)
                }
                Button(AppLocalization.text("Test word")) { self.actions.test(self.entry) }
                    .fluidGlassAction()
                    .font(self.theme.typography.caption)
                    .disabled(self.actions.isTestDisabled)
                    .accessibilityLabel(AppLocalization.format("Test %@", self.entry.replacement))
                    .pichiDictionaryLayout(self.actions, part: .test, entry: self.entry.id)
            }
        }
        .padding(.horizontal, self.theme.metrics.spacing.md)
        .padding(.bottom, self.theme.metrics.spacing.sm)
    }
}

extension View {
    /// Appends the Pichi details under a parent dictionary row; without actions the row is unchanged.
    @ViewBuilder
    func pichiDictionaryRowDetails(_ actions: PichiDictionaryRowActions?, entry: SettingsStore.CustomDictionaryEntry) -> some View {
        if let actions {
            VStack(alignment: .leading, spacing: 0) {
                self
                PichiDictionaryRowDetails(entry: entry, actions: actions)
            }
        } else {
            self
        }
    }

    fileprivate func pichiDictionaryLayout(_ actions: PichiDictionaryRowActions, part: PichiDictionaryRowActions.Part, entry: UUID?) -> some View {
        #if DEBUG
        let space = PichiDictionaryRowActions.layoutSpace
        return self.onGeometryChange(for: CGRect.self) { $0.frame(in: .named(space)) } action: { frame in
            actions.onLayout?(part, entry, frame)
        }
        #else
        return self
        #endif
    }
}
