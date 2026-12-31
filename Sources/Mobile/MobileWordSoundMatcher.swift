import Foundation
import PichiGigaAM

/// Finds a word of the person's own by its sound. The features and their distance are those of the acoustic dictionary of the Mac.
nonisolated enum MobileWordSoundMatcher {
    /// A word as it was said in recordings where a person corrected it. One correction is enough to look for it, so the
    /// calibrated limits of the Mac app do not apply, which need three references.
    struct Known: Sendable {
        let label: String
        let references: [GigaAMAcousticFeatures]
        /// What recognition wrote in those places.
        let spellings: [String]
    }

    /// Measured on 2026-12-30 with GigaAM v3: the same word said again by the same voice is within 0.10 in most cases, and of
    /// 1,100 other spoken words those within it were all written like somebody's name, and none of them was within 0.06.
    private static let unknownLimit: Float = 0.10
    private static let nameLimit: Float = 0.06

    /// The label of the word that was said at `range`, or nil. The caller has made sure that no lexicon knows what was written there.
    static func label(in samples: [Float], at range: Range<Int>, heard: String, among words: [Known]) throws -> String? {
        let features = try GigaAMAcousticFeatures.extract(samples), size = GigaAMAcousticFeatures.dimension
        let first = range.lowerBound / 640, end = min(features.frameCount, (range.upperBound + 639) / 640)
        guard first < end else { return nil }
        let query = try GigaAMAcousticFeatures(values: Array(features.values[(first * size)..<(end * size)]))
        var nearest: (label: String, distance: Float)?, next = Float.infinity
        for word in words {
            guard let distance = try word.references.compactMap({ try GigaAMAcousticMatcher.distance($0, query) }).min() else { continue }
            if distance < nearest?.distance ?? .infinity {
                next = nearest?.distance ?? .infinity
                nearest = distance <= self.limit(heard, for: word) ? (word.label, distance) : ("", distance)
            } else { next = min(next, distance) }
        }
        // Two words that sound alike are not told apart by a hair.
        guard let nearest, !nearest.label.isEmpty, next >= nearest.distance + 0.01, self.isSameForm(heard, nearest.label) else { return nil }
        return nearest.label
    }

    /// A word written like a name may be somebody else's, so it has to sound almost the same.
    private static func limit(_ heard: String, for word: Known) -> Float {
        let isTaught = word.spellings.contains { WordDictionaryIndex.folded($0) == WordDictionaryIndex.folded(heard) }
        return isTaught || heard == heard.lowercased() || WordSounds.isSpelledByEar(heard) ? self.unknownLimit : self.nameLimit
    }

    /// A Russian word is said in many cases, and its sound does not tell which one to write.
    private static func isSameForm(_ heard: String, _ label: String) -> Bool {
        guard WordSounds(label)?.script == .cyrillic, !WordSounds.isCoined(label) else { return true }
        return heard.lowercased().last == label.lowercased().last
    }
}
