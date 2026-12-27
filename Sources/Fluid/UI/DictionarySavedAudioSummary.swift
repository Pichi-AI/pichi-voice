import Foundation

struct DictionarySavedAudioSummary {
    let count: Int
    var heardVariants: [String] = []

    /// Look up profiles once per word ID. Several models can have samples
    /// for the same word, and a rename can make an older label ineligible.
    static func byEntry(
        _ entries: [SettingsStore.CustomDictionaryEntry], profiles: [PronunciationDictionaryProfile]
    ) -> [UUID: Self] {
        let grouped = Dictionary(grouping: profiles, by: \.dictionaryEntryID)
        var summaries: [UUID: Self] = [:]
        for entry in entries {
            guard let matches = grouped[entry.id] else { continue }
            let captures = matches.filter { $0.label.caseInsensitiveCompare(entry.replacement) == .orderedSame }
                .flatMap(\.enrollments)
            if !captures.isEmpty { summaries[entry.id] = Self.from(captures) }
        }
        return summaries
    }

    /// Counts links in committed metadata. A legacy feature-only reference is
    /// not an audio sample; the links do not verify that their files are readable.
    static func from(_ captures: [PronunciationEnrollmentCapture]) -> Self {
        let linked = captures.count(where: { $0.inspectionID != nil || $0.originalAudioID != nil })
        var seen = Set<String>()
        let variants = captures.compactMap(\.observedText).filter { !$0.isEmpty && seen.insert($0).inserted }
        return Self(count: linked, heardVariants: variants)
    }
}
