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

/// One worker per open list. Sorting and localized comparisons never run in the view's body.
actor DictionaryHomeSearch {
    typealias Entry = SettingsStore.CustomDictionaryEntry

    nonisolated struct Request: Equatable, Sendable {
        let entries: [Entry]
        let query: String
        let locale = Locale.current
    }

    nonisolated struct Group: Sendable {
        /// The parent's letter (or "#"). Only the ranked spelling suggestions have no letter.
        let key: String?
        var entries: [Entry]
    }

    nonisolated struct Result: Sendable {
        let request: Request
        let groups: [Group]

        func matching(_ current: Request) -> Self? {
            self.request == current ? self : nil
        }
    }

    private var entries: [Entry] = []
    private var locale = Locale.current
    private var order: [(index: Int, key: String)] = []
    private var spelling: DictionarySpellingIndex?

    func results(
        for request: Request,
        makeIndex: @Sendable ([String]) -> DictionarySpellingIndex = { DictionarySpellingIndex($0) }
    ) throws -> Result {
        try Task.checkCancellation()
        let entries = request.entries
        // Both caches refer to positions. A trigger, case mode or ID edit needs fresh rows but no new word index.
        let wordsChanged = self.entries != entries && !self.entries.elementsEqual(entries, by: { $0.replacement == $1.replacement })
        self.entries = entries
        if wordsChanged || self.locale != request.locale {
            self.locale = request.locale
            self.spelling = nil
            self.order = entries.indices.sorted {
                entries[$0].replacement.localizedCaseInsensitiveCompare(entries[$1].replacement) == .orderedAscending
            }.map { ($0, Self.sectionKey(for: entries[$0].replacement)) }
        }

        // Group after filtering, in order of the first surviving word for each letter.
        let query = request.query.trimmingCharacters(in: .whitespacesAndNewlines)
        var groups: [Group] = []
        var buckets: [String: Int] = [:]
        for (index, key) in self.order {
            try Task.checkCancellation()
            let entry = entries[index]
            guard query.isEmpty || entry.replacement.localizedCaseInsensitiveContains(query) ||
                entry.triggers.contains(where: { $0.localizedCaseInsensitiveContains(query) }) else { continue }
            if let bucket = buckets[key] {
                groups[bucket].entries.append(entry)
            } else {
                buckets[key] = groups.count
                groups.append(Group(key: key, entries: [entry]))
            }
        }

        if groups.isEmpty, !entries.isEmpty, !query.isEmpty {
            try Task.checkCancellation()
            let index = self.spelling ?? makeIndex(entries.map(\.replacement))
            // A cancelled initializer can return a partial index. Never reuse it on the next keystroke.
            try Task.checkCancellation()
            self.spelling = index
            let positions = index.suggestions(for: query, limit: 5)
            if !positions.isEmpty { groups.append(Group(key: nil, entries: positions.map { entries[$0] })) }
        }
        try Task.checkCancellation()
        return Result(request: request, groups: groups)
    }

    private static func sectionKey(for word: String) -> String {
        guard let first = word.trimmingCharacters(in: .whitespacesAndNewlines).first, first.isLetter else { return "#" }
        return String(first).uppercased()
    }
}
