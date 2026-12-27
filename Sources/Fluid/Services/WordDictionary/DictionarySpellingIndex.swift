import Foundation

/// Read-only suggestions for dictionary browsers. A close spelling cannot
/// authorize a replacement in a transcript or a change to the dictionary.
nonisolated struct DictionarySpellingIndex: Sendable {
    private struct Candidate: Sendable {
        let position: Int
        let letters: UInt64
    }

    /// The same folded spelling serves substring search and typo suggestions.
    private let keys: [String]
    private let byLength: [Int: [Candidate]]

    init(_ words: [String]) {
        var keys: [String] = []
        var groups: [Int: [Candidate]] = [:]
        keys.reserveCapacity(words.count)
        for (position, word) in words.enumerated() {
            if position.isMultiple(of: 64), Task.isCancelled { break }
            let key = Self.folded(word)
            keys.append(key)
            // Preserve short abbreviations for literal search only.
            guard let letters = Self.letterMask(key), key.count > 5 || !word.allSatisfy(\.isUppercase) else { continue }
            groups[key.count, default: []].append(Candidate(position: position, letters: letters))
        }
        self.keys = keys
        self.byLength = groups
    }

    static func folded(_ text: String) -> String {
        // Compose ё before folding. Lowercasing can introduce a decomposed
        // letter again (J + caron), so compose the key before masking it.
        let key = WordDictionaryIndex.folded(text.precomposedStringWithCanonicalMapping)
        return key.precomposedStringWithCanonicalMapping
    }

    /// Keep original positions and every direct hit, even in a very large list.
    func containing(_ query: String) -> [Int] {
        let text = Self.folded(query.trimmingCharacters(in: .whitespacesAndNewlines))
        var result: [Int] = []
        for position in self.keys.indices {
            if position.isMultiple(of: 64), Task.isCancelled { return [] }
            if text.isEmpty || self.keys[position].contains(text) { result.append(position) }
        }
        return result
    }

    /// Use only the nearest tier. Equal distances retain input order across
    /// length buckets, without collecting or sorting the entire vocabulary.
    func suggestions(for query: String, limit: Int) -> [Int] {
        guard limit > 0, !Task.isCancelled, query.utf8.count <= 1024 else { return [] }
        let key = Self.folded(query.trimmingCharacters(in: .whitespacesAndNewlines))
        guard let letters = Self.letterMask(key) else { return [] }
        let length = key.count
        var best = length < 8 ? 1 : 2
        var positions: [Int] = []
        for size in (length - best)...(length + best) {
            guard abs(length - size) <= best, let candidates = self.byLength[size] else { continue }
            for (offset, item) in candidates.enumerated() {
                if offset.isMultiple(of: 64), Task.isCancelled { return [] }
                // Each edit can add at most one new letter and remove at most
                // one distinct letter. Collisions only admit extra comparisons.
                guard (item.letters & ~letters).nonzeroBitCount <= best,
                      (letters & ~item.letters).nonzeroBitCount <= best else { continue }
                let distance = DictionaryCorrectionEditPolicy.editDistance(key, self.keys[item.position], limit: best)
                guard distance <= best else { continue }
                if distance < best {
                    best = distance
                    positions.removeAll(keepingCapacity: true)
                }
                let rank = positions.firstIndex { $0 > item.position } ?? positions.count
                if rank < limit {
                    positions.insert(item.position, at: rank)
                    if positions.count > limit { positions.removeLast() }
                }
            }
        }
        return positions
    }

    /// Restrict approximate matching to words. Identifiers, numbers and
    /// Cyrillic mixed with other scripts remain searchable by their literal text.
    private static func letterMask(_ key: String) -> UInt64? {
        guard key.utf8.count <= 1024, (4...WordDictionaryFile.maximumLength).contains(key.count) else { return nil }
        var mask: UInt64 = 0
        var cyrillic = false, other = false
        var count = 0
        for character in key {
            if character == " " || character == "-" || character == "'" { continue }
            guard character.isLetter, let first = character.unicodeScalars.first else { return nil }
            switch first.value {
            case 0x0400...0x052F, 0x1C80...0x1C8F, 0xA640...0xA69F: cyrillic = true
            default: other = true
            }
            if cyrillic && other { return nil }
            mask |= 1 << (first.value & 63)
            count += 1
        }
        return count >= 4 ? mask : nil
    }
}
