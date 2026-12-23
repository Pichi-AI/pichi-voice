import Foundation

/// Exact displayed text and UTF-16 occurrence owned by one temporary word editor.
/// The store of that text remains responsible for checking the profile and persistence.
nonisolated struct DictionaryInlineTextEdit: Equatable {
    let sourceText: String
    let range: NSRange

    init?(sourceText: String, range: NSRange) {
        guard range.location != NSNotFound, range.location >= 0, range.length > 0,
              range.length <= 320, let swiftRange = Range(range, in: sourceText),
              sourceText.indices.contains(swiftRange.lowerBound),
              swiftRange.upperBound == sourceText.endIndex || sourceText.indices.contains(swiftRange.upperBound) else { return nil }
        let selected = (sourceText as NSString).substring(with: range)
        guard selected.rangeOfCharacter(from: .alphanumerics) != nil,
              selected.rangeOfCharacter(from: .newlines) == nil else { return nil }
        self.sourceText = sourceText
        self.range = range
    }

    var heardText: String { (self.sourceText as NSString).substring(with: self.range) }

    func replacing(with replacement: String) -> String? {
        guard replacement.utf16.count <= 320,
              replacement.rangeOfCharacter(from: .newlines) == nil else { return nil }
        return (self.sourceText as NSString).replacingCharacters(in: self.range, with: replacement)
    }

    /// The same words with only their surroundings, so learning from a correction inside
    /// an hour of speech costs as much as from one inside a sentence.
    func excerpt(radius: Int = 400) -> DictionaryInlineTextEdit {
        let source = self.sourceText as NSString
        let start = max(0, self.range.location - radius)
        let end = min(source.length, NSMaxRange(self.range) + radius)
        let window = source.rangeOfComposedCharacterSequences(for: NSRange(location: start, length: end - start))
        return DictionaryInlineTextEdit(
            sourceText: source.substring(with: window),
            range: NSRange(location: self.range.location - window.location, length: self.range.length)
        ) ?? self
    }

    private static let word = try? NSRegularExpression(pattern: #"[\p{L}\p{M}\p{N}]+(?:['’\-][\p{L}\p{M}\p{N}]+)*"#)

    static func wordRanges(in text: String) -> [NSRange] {
        guard let regex = self.word else { return [] }
        return regex.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length))
            .map(\.range)
    }

    static func wordRange(at location: Int, in ranges: [NSRange]) -> NSRange? {
        guard location >= 0 else { return nil }
        var lower = 0
        var upper = ranges.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            let range = ranges[middle]
            if location < range.location { upper = middle }
            else if location >= NSMaxRange(range) { lower = middle + 1 }
            else { return range }
        }
        return nil
    }

    /// Dragging across part of several words selects their complete contiguous
    /// phrase, so a compound term reaches the editor and dictionary as one value.
    static func phraseRange(for selection: NSRange, in ranges: [NSRange]) -> NSRange? {
        guard selection.location != NSNotFound, selection.location >= 0, selection.length > 0,
              selection.length <= Int.max - selection.location else { return nil }
        let selected = ranges.filter { NSIntersectionRange($0, selection).length > 0 }
        guard let first = selected.first, let last = selected.last else { return nil }
        return NSRange(location: first.location, length: NSMaxRange(last) - first.location)
    }

    static func editingRanges(in text: String, fragments: [NSRange]) -> [NSRange] {
        var groups: [NSRange] = []
        for range in fragments.sorted(by: { $0.location == $1.location ? $0.length > $1.length : $0.location < $1.location })
        where DictionaryInlineTextEdit(sourceText: text, range: range) != nil {
            if groups.last.map({ NSMaxRange($0) <= range.location }) ?? true { groups.append(range) }
        }
        return (wordRanges(in: text).filter { word in
            !groups.contains { NSIntersectionRange(word, $0).length > 0 }
        } + groups).sorted { $0.location < $1.location }
    }
}
