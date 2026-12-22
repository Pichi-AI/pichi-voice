import SwiftUI

struct DictionarySavedAudioSummary {
    let count: Int
    var heardVariants: [String] = []

    /// Counts links in committed metadata. A legacy feature-only reference is
    /// not an audio sample; the links do not verify that their files are readable.
    static func from(_ captures: [PronunciationEnrollmentCapture]) -> Self {
        let linked = captures.count(where: { $0.inspectionID != nil || $0.originalAudioID != nil })
        var seen = Set<String>()
        let variants = captures.compactMap(\.observedText).filter { !$0.isEmpty && seen.insert($0).inserted }
        return Self(count: linked, heardVariants: variants)
    }
}

struct DictionarySavedAudioSummaryView: View {
    let summary: DictionarySavedAudioSummary
    let onManage: () -> Void
    @Environment(\.theme) private var theme

    var body: some View {
        if self.summary.count > 0 {
            Button(action: self.onManage) {
                Label(AppLocalization.format("Recordings (%lld)", self.summary.count), systemImage: "waveform")
            }
            .fluidGlassAction()
            .font(self.theme.typography.caption)
        }
    }
}

/// Literal rules and acoustic observations have distinct labels in both word lists.
struct DictionarySavedSpellingsView: View {
    let entry: SettingsStore.CustomDictionaryEntry
    var heardVariants: [String] = []
    var showsTriggers = true
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if self.showsTriggers, !self.entry.triggers.isEmpty {
                Text(AppLocalization.format("Auto-replace: %@", self.entry.triggers.joined(separator: ", ")))
                    .lineLimit(2)
            }
            let heard = self.heardVariants.filter { value in
                value.caseInsensitiveCompare(self.entry.replacement) != .orderedSame &&
                    !self.entry.triggers.contains { $0.caseInsensitiveCompare(value) == .orderedSame }
            }
            if !heard.isEmpty {
                Text(AppLocalization.format("Recognized as: %@", heard.joined(separator: ", ")))
                    .lineLimit(2)
            }
        }
        .font(self.theme.typography.caption)
        .foregroundStyle(self.theme.palette.secondaryText)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
