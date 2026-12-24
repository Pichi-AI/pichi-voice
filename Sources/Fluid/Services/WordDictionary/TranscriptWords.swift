import Foundation

/// One paragraph of a finished recording as words a person can point at and correct. The screen shows its
/// text, the store keeps its rows: recognition often gives every word a row of its own.
nonisolated struct TranscriptWords: Equatable, Sendable {
    typealias Correction = WordDictionaryCorrector.Correction

    struct Row: Equatable, Sendable {
        let id: MeetingTranscriptSegmentID
        let text: String
        /// What recognition wrote, when words of the row were corrected since.
        let heard: String?
    }

    /// A corrected place and what recognition wrote there.
    struct Change: Equatable, Sendable {
        let range: Range<String.Index>
        let heard: String
    }

    let text: String
    let rows: [Row]

    // MARK: - Pointing at a word

    /// The word at a position, nil between words. A corrected place counts as one word, however many it has.
    func word(at position: String.Index) -> Range<String.Index>? {
        func holds(_ range: Range<String.Index>) -> Bool { range.lowerBound <= position && position <= range.upperBound }
        return self.changes.first { holds($0.range) }?.range ?? WordDictionaryCorrector.tokens(in: self.text).first(where: holds)
    }

    /// The whole words a selection touches, nil when there are none.
    func words(in selection: Range<String.Index>) -> Range<String.Index>? {
        let touched = (self.changes.map(\.range) + WordDictionaryCorrector.tokens(in: self.text)).filter { $0.overlaps(selection) }
        guard let start = touched.map(\.lowerBound).min(), let end = touched.map(\.upperBound).max() else { return nil }
        return start..<end
    }

    /// The row a word begins in.
    func row(at position: String.Index) -> MeetingTranscriptSegmentID? {
        let ranges = WordRowEdits.ranges(of: self.rows.map(\.text), in: self.text) ?? []
        return zip(self.rows, ranges).first { position < $0.1.upperBound }?.0.id
    }

    /// A capital letter after the end of a sentence says nothing about the word itself.
    func startsSentence(at position: String.Index) -> Bool {
        self.text[..<position].last { !$0.isWhitespace && !"\"'«“„([".contains($0) }.map { ".!?…".contains($0) } ?? true
    }

    // MARK: - What recognition wrote

    /// Places where the text is no longer what recognition wrote.
    var changes: [Change] {
        /// Cleanup leaves an empty mark in place of the recognized words.
        func isKnown(_ row: Row) -> Bool { row.heard?.isEmpty == false }
        guard self.rows.contains(where: isKnown), let ranges = WordRowEdits.ranges(of: self.rows.map(\.text), in: self.text) else { return [] }
        var changes: [Change] = [], start = 0
        while start < self.rows.count {
            // A correction stands in the row where it begins and empties the others it took, so they belong together. A sign
            // goes along with the word before it, because nobody can point at it.
            let end = self.rows[(start + 1)...].firstIndex { $0.text.contains { $0.isLetter || $0.isNumber } } ?? self.rows.count
            if self.rows[start..<end].contains(where: isKnown) {
                changes += self.changes(
                    in: ranges[start].lowerBound..<ranges[end - 1].upperBound, since: Self.joined(self.rows[start..<end].map { $0.heard ?? $0.text })
                )
            }
            start = end
        }
        return changes
    }

    /// What recognition wrote at a place.
    func heard(at place: Range<String.Index>) -> String { self.heard(at: place, before: self.changes) }

    private func heard(at place: Range<String.Index>, before changes: [Change]) -> String {
        var heard = "", end = place.lowerBound
        for change in changes where place.lowerBound <= change.range.lowerBound && change.range.upperBound <= place.upperBound {
            heard += self.text[end..<change.range.lowerBound] + change.heard
            end = change.range.upperBound
        }
        return heard + self.text[end..<place.upperBound]
    }

    private static func joined(_ rows: [String]) -> String {
        rows.indices.map { index in
            MeetingTranscriptExporter.DisplayParagraph.separator(after: index > 0 ? rows[index - 1] : nil, before: rows[index]) + rows[index]
        }.joined()
    }

    /// Words are compared together with their marks: one that came with a correction may have joined two words, as in
    /// "Node.js", or stands before the word, as in "«Ромашка»".
    private func changes(in place: Range<String.Index>, since heard: String) -> [Change] {
        let spoken = heard.split(whereSeparator: \.isWhitespace), shown = self.text[place].split(whereSeparator: \.isWhitespace)
        func isWord(_ part: Substring) -> Bool { part.contains { $0.isLetter || $0.isNumber } }
        var removed: Set<Int> = [], inserted: Set<Int> = []
        for change in shown.difference(from: spoken) {
            switch change {
            case let .remove(offset, _, _): removed.insert(offset)
            case let .insert(offset, _, _): inserted.insert(offset)
            }
        }
        var places: [(old: Range<Int>, new: Range<Int>)] = [], old = 0, new = 0
        while old < spoken.count || new < shown.count {
            var oldEnd = old, newEnd = new
            while removed.contains(oldEnd) || inserted.contains(newEnd) {
                if removed.contains(oldEnd) { oldEnd += 1 }
                if inserted.contains(newEnd) { newEnd += 1 }
            }
            let before = spoken[old..<oldEnd], after = shown[new..<newEnd]
            if before.isEmpty, after.isEmpty {
                (oldEnd, newEnd) = (old + 1, new + 1)
            } else if before.contains(where: isWord), after.contains(where: isWord) {
                // Neighbours are corrected apart, as in "прегабалин, омепразол" for "при габалин, омепрозол".
                let pairs = min(before.count, after.count) > 1 ? WordDictionaryLearning.matches(Array(before), Array(after)) : []
                var start = (old: old, new: new)
                for pair in pairs.filter({ $0.heard.contains { isWord(spoken[old + $0]) } && $0.written.contains { isWord(shown[new + $0]) } }).dropFirst() {
                    let next = (old: old + pair.heard.lowerBound, new: new + pair.written.lowerBound)
                    places.append((start.old..<next.old, start.new..<next.new))
                    start = next
                }
                places.append((start.old..<oldEnd, start.new..<newEnd))
            } else if let word = shown[(places.last?.new.upperBound ?? 0)..<new].lastIndex(where: isWord) {
                // What came or went has no pair of its own, so the word before it stands for both.
                places.append((max(0, old - (new - word))..<oldEnd, word..<newEnd))
            } else if let last = places.popLast() {
                places.append((last.old.lowerBound..<oldEnd, last.new.lowerBound..<newEnd))
            } else if oldEnd < spoken.count, newEnd < shown.count, isWord(shown[newEnd]) {
                (oldEnd, newEnd) = (oldEnd + 1, newEnd + 1)
                places.append((old..<oldEnd, new..<newEnd))
            }
            (old, new) = (oldEnd, newEnd)
        }
        return places.map { place in
            var now = self.text[shown[place.new.lowerBound].startIndex..<shown[place.new.upperBound - 1].endIndex]
            var then = heard[spoken[place.old.lowerBound].startIndex..<spoken[place.old.upperBound - 1].endIndex]
            // A comma that was there before is no part of the change.
            func isMark(_ character: Character) -> Bool { !character.isLetter && !character.isNumber && character != "#" && character != "+" }
            while let mark = now.first, mark == then.first, isMark(mark) { (now, then) = (now.dropFirst(), then.dropFirst()) }
            while let mark = now.last, mark == then.last, isMark(mark) { (now, then) = (now.dropLast(), then.dropLast()) }
            return Change(range: now.startIndex..<now.endIndex, heard: String(then))
        }
    }

    // MARK: - Correcting

    /// The rows that change with these places, or nil when the text is not what the rows make.
    func edits(_ corrections: [Correction]) -> [MeetingTranscriptWordEdit]? {
        guard let corrected = WordRowEdits.rows(self.rows.map(\.text), readAs: self.text, applying: corrections) else { return nil }
        var edits: [MeetingTranscriptWordEdit] = [], kept: MeetingTranscriptWordEdit?
        for (row, text) in zip(self.rows, corrected) {
            let edit = MeetingTranscriptWordEdit(segmentID: row.id, expectedText: row.text, text: text)
            if row.text != text {
                // "да да" becomes "да" in its first row, which goes along to show that no speech was erased.
                if text.isEmpty, let kept { edits.append(kept) }
                edits.append(edit)
                kept = nil
            } else if !text.isEmpty {
                kept = edit
            }
        }
        return edits
    }

    /// Other places that read the same and were heard the same.
    private func places(like shown: String, heard: String) -> [Change] {
        guard self.text.range(of: shown, options: .caseInsensitive) != nil else { return [] }
        let tokens = WordDictionaryCorrector.tokens(in: self.text), length = WordDictionaryCorrector.tokens(in: shown).count
        guard length > 0 else { return [] }
        let changes = self.changes, phrases = tokens.indices.dropLast(length - 1).map { tokens[$0].lowerBound..<tokens[$0 + length - 1].upperBound }
        // A corrected place may begin or end with a mark, as ".NET" does.
        return (phrases + changes.map(\.range).filter { !phrases.contains($0) }).filter { Self.isSame(String(self.text[$0]), shown) }
            .map { Change(range: $0, heard: self.heard(at: $0, before: changes)) }.filter { Self.isSame($0.heard, heard) }
            .sorted { $0.range.lowerBound < $1.range.lowerBound }
    }

    private static func isSame(_ first: String, _ second: String) -> Bool {
        WordDictionaryIndex.folded(first) == WordDictionaryIndex.folded(second)
    }

    /// Whether whole words of a text are these.
    private static func holds(_ text: String, _ words: String) -> Bool {
        text.ranges(of: words).contains { range in
            ![text[..<range.lowerBound].last, text[range.upperBound...].first].contains { $0.map { $0.isLetter || $0.isNumber } == true }
        }
    }

    /// Where the same words were heard the same way first.
    static func place(like shown: String, heard: String, in paragraphs: [TranscriptWords]) -> (paragraph: Int, range: Range<String.Index>)? {
        for (index, words) in paragraphs.enumerated() {
            if let place = words.places(like: shown, heard: heard).first { return (index, place.range) }
        }
        return nil
    }

    /// The word a correction teaches. At the start of a sentence a capital letter belongs to the word only
    /// when the dictionary has it or, for a new word, when the recording never has it small.
    static func spelling(
        _ written: String, at place: Range<String.Index>, of paragraph: Int, in paragraphs: [TranscriptWords], by dictionary: WordDictionaryCorrector
    ) -> String {
        let words = paragraphs[paragraph], heard = words.heard(at: place)
        guard words.startsSentence(at: place.lowerBound), written.dropFirst() == written.dropFirst().lowercased(),
              let first = heard.first, first.isUppercase else { return written }
        let small = written.prefix(1).lowercased() + written.dropFirst()
        if let known = dictionary.position(of: written) { return dictionary.words[known].text.first?.isUppercase == true ? written : small }
        // "Пичи" may be an ordinary word elsewhere, "Pichi" is a name.
        guard WordSounds(heard)?.script == WordSounds(written)?.script else { return written }
        let said = first.lowercased() + heard.dropFirst()
        let isEverSmall = paragraphs.contains { words in
            words.text.contains(said) && WordDictionaryCorrector.tokens(in: words.text).contains { words.text[$0.lowerBound...].hasPrefix(said) }
        }
        return isEverSmall ? small : written
    }

    /// One correction carried through a recording.
    struct Fix: Equatable, Sendable {
        var edits: [MeetingTranscriptWordEdit] = []
        /// How many places it changed.
        var places = 0
        /// Places that read the same and stay as they are, because the word may be right there.
        var others = 0
        /// What those places read.
        var sought = ""
    }

    /// Corrects one place and with it every other one the app would now write that way by itself. Otherwise
    /// the same words elsewhere are only counted, unless the person asked for them as well: `written` is then
    /// the word the correction taught. Nil when the recording has changed meanwhile.
    static func fix(
        _ place: Range<String.Index>, of paragraph: Int, to written: String, in paragraphs: [TranscriptWords],
        by dictionary: WordDictionaryCorrector, isRussian: Bool, everywhere: Bool = false
    ) -> Fix? {
        let source = paragraphs[paragraph], shown = String(source.text[place]), heard = source.heard(at: place)
        // What stands beside the word is meant for its place alone, whether it is typed now or was typed before.
        let word = WordDictionaryLearning.said(written, as: heard), shownWord = WordDictionaryLearning.said(shown, as: heard)
        let isPutBack = word == WordDictionaryLearning.bare(heard)
        let automatic = dictionary.corrected(heard, isRussian: isRussian)
        // Only the letter case tells two spellings of one word apart.
        let isKnownNow = Self.isSame(heard, word) ? automatic == word : Self.isSame(automatic, word)
        // The words it now writes there by itself, as the person did. A phrase may hold several.
        let known = Set(
            dictionary.corrections(in: heard, isRussian: isRussian).filter { isKnownNow || Self.holds(word, $0.text) }.compactMap(\.word)
                + (isKnownNow ? [dictionary.position(of: word)] : []).compactMap { $0 }
        )
        let elsewhere = everywhere ? word : Self.spelling(word, at: place, of: paragraph, in: paragraphs, by: dictionary)
        var fix = Fix(sought: shownWord == WordDictionaryLearning.bare(shown) ? shown : shownWord)
        // Another dose is meant for this place alone, and elsewhere only the word beside it is corrected.
        let isOtherDose = !WordDictionaryLearning.keepsNumbers(heard, word)
        for (index, words) in paragraphs.enumerated() {
            func text(at range: Range<String.Index>) -> String { WordDictionaryCorrector.capitalized(elsewhere, like: words.text[range]) }
            var corrections = index == paragraph ? [Correction(range: place, text: everywhere ? text(at: place) : written, in: words.text[...])] : []
            func isFree(_ range: Range<String.Index>) -> Bool { !corrections.contains { $0.range.overlaps(range) } }
            let byItself = known.isEmpty ? [] : dictionary.corrections(in: words.text, isRussian: isRussian).filter { $0.word.map(known.contains) == true }
            // Places of "да да" in "да да да" overlap, and only one of them can change.
            var same: [Change] = []
            for other in words.places(like: fix.sought, heard: heard) where !isOtherDose && isFree(other.range) && same.last?.range.overlaps(other.range) != true {
                same.append(other)
            }
            for other in same {
                let correction = Correction(range: other.range, text: isPutBack ? other.heard : text(at: other.range), in: words.text[...])
                guard !correction.isMade(in: words.text), isFree(correction.range) else { continue }
                // The app writes "IT" for "it", but leaves "keep it simple" as it was heard.
                let isKnownHere = isKnownNow && (words.text[other.range] != other.heard || byItself.contains { $0.range.overlaps(other.range) })
                if isKnownHere || everywhere { corrections.append(correction) } else { fix.others += 1 }
            }
            // The same words elsewhere wait for the person as a whole.
            corrections += byItself.filter { found in isFree(found.range) && !same.contains { $0.range.overlaps(found.range) } }
            corrections.removeAll { $0.isMade(in: words.text) }
            guard !corrections.isEmpty else { continue }
            guard let edits = words.edits(corrections.sorted { $0.range.lowerBound < $1.range.lowerBound }) else { return nil }
            fix.edits += edits
            fix.places += corrections.count
        }
        return fix
    }
}
