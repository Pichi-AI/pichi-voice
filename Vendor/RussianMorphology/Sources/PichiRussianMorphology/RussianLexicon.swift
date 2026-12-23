import CRussianMorphology
import Foundation

/// Answers one question about the same compiled dictionary: is this an existing Russian word, in any
/// of its forms. The answer is a lookup of about a microsecond, so a caller can ask it for every word
/// of a text, unlike `SensitiveDictionaryMorphologySnapshot.forms(for:)`, which builds a paradigm.
public struct RussianLexicon: Sendable {
    public enum Kind: Sendable {
        case word
        /// Written with capital letters only: a surname, a city, an abbreviation.
        case name
    }

    public init() {}

    public func contains(_ word: String) throws -> Bool { try self.kind(of: word) != nil }

    /// Letter case does not matter. Other scripts, digits, several words and unlisted names are not in the
    /// dictionary. Throws when the lookup itself fails, so that a failure never reads as "no such word".
    public func kind(of word: String) throws -> Kind? {
        var spelling = word.precomposedStringWithCanonicalMapping.lowercased()
        guard !spelling.isEmpty, spelling.utf8.count <= 128, spelling.unicodeScalars.allSatisfy({
            (0x0430...0x044f).contains($0.value) || $0.value == 0x0451 || $0.value == 0x2d
        }) else { return nil }
        let result = spelling.withUTF8 { bytes in
            bytes.withMemoryRebound(to: CChar.self) { pichi_russian_word_known($0.baseAddress, $0.count) }
        }
        guard result >= 0 else { throw SensitiveDictionaryMorphologyError.resourceFailure }
        return switch result {
        case 0: nil
        case 1: .word
        default: .name
        }
    }
}
