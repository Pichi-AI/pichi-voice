import Foundation

/// A paragraph is read as one text but stored in rows, often one row per word. This writes a change
/// made in the text back into the rows, so every row keeps its time, speaker and identity.
nonisolated enum WordRowEdits {
    /// The rows after the corrections, or nil when the text is not the one these rows make.
    static func rows(_ rows: [String], readAs text: String, applying corrections: [WordDictionaryCorrector.Correction]) -> [String]? {
        guard let ranges = self.ranges(of: rows, in: text) else { return nil }
        func isInside(_ position: String.Index) -> Bool {
            corrections.contains { $0.range.lowerBound < position && position < $0.range.upperBound }
        }
        var result = Array(repeating: "", count: rows.count), owner = 0
        for (row, range) in ranges.enumerated() {
            // A row that lost its beginning to a correction leaves the rest to the row where that began:
            // the reader would put a space before it otherwise.
            if !isInside(range.lowerBound) { owner = row }
            var end = range.lowerBound
            for correction in corrections where correction.range.overlaps(range) {
                result[owner] += text[end..<max(end, correction.range.lowerBound)]
                if correction.range.lowerBound >= range.lowerBound {
                    // The reader takes the dot of ".NET" or ".5" for a full stop and joins it to the word before, so in
                    // front of such a word the row begins with a space.
                    let isDotted = self.isDotted(correction.text)
                    if isDotted || self.isDotted(text[correction.range]), result[owner].allSatisfy({ $0 == " " }) {
                        result[owner] = isDotted && text[..<correction.range.lowerBound].last == " " ? " " : ""
                    }
                    result[owner] += correction.text
                }
                end = min(range.upperBound, correction.range.upperBound)
            }
            result[owner] += text[end..<range.upperBound]
        }
        return result
    }

    private static func isDotted(_ text: some StringProtocol) -> Bool {
        guard text.first == ".", let next = text.dropFirst().first else { return false }
        return next.isLetter || next.isNumber
    }

    /// Rows are read one after another, some of them separated by a space.
    static func ranges(of rows: [String], in text: String) -> [Range<String.Index>]? {
        var ranges: [Range<String.Index>] = [], end = text.startIndex
        for row in rows {
            var start = end
            if !text[start...].hasPrefix(row), text[start...].first == " " { start = text.index(after: start) }
            guard text[start...].hasPrefix(row) else { return nil }
            end = text.index(start, offsetBy: row.count)
            ranges.append(start..<end)
        }
        return end == text.endIndex ? ranges : nil
    }
}
