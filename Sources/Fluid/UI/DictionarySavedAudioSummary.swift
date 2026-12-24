import Foundation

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
