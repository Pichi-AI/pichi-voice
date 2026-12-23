import Foundation

/// Where the words of a text are in its sound, for a reader who clicks one of them.
nonisolated struct TranscriptWordTimes: Equatable {
    /// A piece of the text heard between two known moments: one word, or a phrase whose words have no times of their own.
    struct Part: Equatable {
        let range: NSRange
        let start: TimeInterval
        let end: TimeInterval
        /// False when its first word has no time of its own, only the sound around it has.
        var isStartKnown = true
    }

    struct Place: Equatable {
        /// Where to begin playing, a little before the word.
        let seconds: TimeInterval
        /// False for an estimate by letters. Nobody may take that for the time of the word.
        let isExact: Bool
    }

    /// What a model heard: one word, or a phrase of which at most the beginning is known.
    struct Heard: Equatable {
        let text: String
        let start: TimeInterval?
    }

    private struct Word {
        let text: String
        let range: NSRange
    }

    /// Models give a word the moment they recognised its first letters, which is a little after it began.
    private static let leadIn = 0.2
    /// Inside a piece this short an estimate is as good as the times the models give.
    private static let shortPiece = 1.0

    let parts: [Part]

    /// `parts` come in the order of the text and may include punctuation.
    init(_ text: String, parts: [Part]) {
        let source = text as NSString
        self.parts = parts.compactMap { part in
            // A quotation mark before a word is not the word.
            let first = source.rangeOfCharacter(from: .alphanumerics, options: [], range: part.range)
            guard first.location != NSNotFound else { return nil }
            return Part(range: NSRange(location: first.location, length: NSMaxRange(part.range) - first.location),
                        start: part.start, end: part.end, isStartKnown: part.isStartKnown)
        }
    }

    /// The times stored beside `original`, for a text that can have been corrected or rewritten since.
    /// Without them, or before the first and after the last, only the limits of its sound are known.
    init(_ text: String, stored: String?, for original: String, during sound: ClosedRange<TimeInterval>) {
        let words = Self.words(in: text), before = Self.words(in: original).map(\.text)
        var starts = Self.starts(from: stored ?? "")
        // Times of another text would name wrong places.
        if starts.count != before.count { starts = [TimeInterval?](repeating: nil, count: before.count) }
        if text != original { starts = Self.starts(of: words.map(\.text), rewrittenFrom: before, at: starts) }
        // A known word opens a piece that lasts until the next known one. The first piece begins with the sound.
        var opening = starts.indices.compactMap { index in starts[index].map { (index: index, start: $0) } }
        if let first = words.indices.first, opening.first?.index != first { opening.insert((first, sound.lowerBound), at: 0) }
        self.init(text, parts: opening.indices.map { number in
            let next = number + 1 < opening.count ? opening[number + 1] : (index: words.count, start: sound.upperBound)
            let range = NSUnionRange(words[opening[number].index].range, words[next.index - 1].range)
            return Part(range: range, start: opening[number].start, end: next.start, isStartKnown: starts[opening[number].index] != nil)
        })
    }

    func place(of word: NSRange) -> Place? {
        guard let part = self.parts.last(where: { $0.range.location <= word.location }) ?? self.parts.first else { return nil }
        let share = Double(word.location - part.range.location) / Double(part.range.length)
        // A sentence that a rewritten text has moved ends before it starts. What follows its last known word is anywhere.
        let isShort = (0...Self.shortPiece).contains(part.end - part.start), spent = max(0, part.end - part.start)
        guard share > 0 else { return Place(seconds: max(0, part.start - Self.leadIn), isExact: part.isStartKnown || isShort) }
        // The longer the piece, the further off an estimate can be. Rather a few words too many than a missed one.
        let margin = Self.leadIn + min(spent / 10, 3)
        return Place(seconds: max(0, part.start - Self.leadIn, part.start + spent * min(share, 1) - margin), isExact: isShort)
    }

    // MARK: - Stored beside a text

    /// The times of the words of `text`, which the model heard as `heard`, to be stored beside it: for each word
    /// the hundredths of a second since the one before, or "-" where nobody knows. Nil without any known word.
    static func stored(for text: String, heard: [Heard]) -> String? {
        let heardWords = heard.flatMap { part in
            Self.words(in: part.text).enumerated().map { (text: $1.text, start: $0 == 0 ? part.start : nil) }
        }
        let starts = Self.starts(of: Self.words(in: text).map(\.text), heardAs: heardWords.map(\.text), at: heardWords.map(\.start))
        return starts.contains { $0 != nil } ? Self.stored(starts) : nil
    }

    /// The same times beside the corrected text.
    static func stored(_ stored: String, for original: String, corrected text: String) -> String {
        let before = Self.words(in: original).map(\.text), starts = Self.starts(from: stored)
        guard before.count == starts.count else { return stored }
        return Self.stored(Self.starts(of: Self.words(in: text).map(\.text), heardAs: before, at: starts))
    }

    private static func stored(_ starts: [TimeInterval?]) -> String {
        var last = 0
        return starts.map { start in
            guard let start, start.isFinite, start >= 0 else { return "-" }
            let now = max(last, Int((start * 100).rounded()))
            defer { last = now }
            return String(now - last)
        }.joined(separator: " ")
    }

    private static func starts(from stored: String) -> [TimeInterval?] {
        var last = 0
        return stored.split(separator: " ").map { step in
            guard let step = Int(step), (0...100_000_000).contains(step) else { return nil }
            last += step
            return Double(last) / 100
        }
    }

    // MARK: - The same words in two texts

    /// The starts of the words of `new`. Words both texts share keep theirs. As many words in the place of as many others
    /// take over their starts, of more or fewer only the first one does.
    private static func starts(of new: [String], heardAs old: [String], at starts: [TimeInterval?]) -> [TimeInterval?] {
        var result = [TimeInterval?](repeating: nil, count: new.count)
        var last = (old: -1, new: -1)
        for pair in Self.pairs(old.map(Self.letters), new.map(Self.letters)) + [(old: old.count, new: new.count)] {
            let before = (last.old + 1)..<pair.old, after = (last.new + 1)..<pair.new
            if before.count == after.count {
                for (old, new) in zip(before, after) { result[new] = starts[old] }
            } else if let old = before.first, let new = after.first {
                result[new] = starts[old]
            }
            if pair.new < new.count { result[pair.new] = starts[pair.old] }
            last = pair
        }
        return result
    }

    /// A longer word said once and written once is the same word, wherever a rewritten text has put it.
    private static func starts(of new: [String], rewrittenFrom old: [String], at starts: [TimeInterval?]) -> [TimeInterval?] {
        var result = self.starts(of: new, heardAs: old, at: starts)
        func single(_ words: [String]) -> [String: Int] {
            Dictionary(grouping: words.indices) { Self.letters(words[$0]) }.filter { $0.count > 3 && $1.count == 1 }.compactMapValues(\.first)
        }
        let said = single(old)
        for (word, place) in single(new) where result[place] == nil { result[place] = said[word].flatMap { starts[$0] } }
        return result
    }

    /// The words both lists have in the same order. A long text is compared piece by piece, so a change at its
    /// beginning and another one at its end do not cost the square of its length.
    private static func pairs(_ old: [String], _ new: [String]) -> [(old: Int, new: Int)] {
        let window = 512
        var result: [(old: Int, new: Int)] = [], place = (old: 0, new: 0)
        while place.old < old.count, place.new < new.count {
            let before = Array(old[place.old...].prefix(window)), after = Array(new[place.new...].prefix(window))
            var removed = Set<Int>(), inserted = Set<Int>()
            for change in after.difference(from: before) {
                switch change {
                case let .remove(offset, _, _): removed.insert(offset)
                case let .insert(offset, _, _): inserted.insert(offset)
                }
            }
            var found = Array(zip(before.indices.filter { !removed.contains($0) }, after.indices.filter { !inserted.contains($0) }))
            let isLast = place.old + before.count == old.count && place.new + after.count == new.count
            // What follows this piece can still change the pairs near its end.
            if !isLast { found.removeAll { $0.0 >= window / 2 || $0.1 >= window / 2 } }
            result += found.map { (old: place.old + $0.0, new: place.new + $0.1) }
            if isLast { break }
            place = found.last.map { (place.old + $0.0 + 1, place.new + $0.1 + 1) } ?? (place.old + window / 2, place.new + window / 2)
        }
        return result
    }

    /// Punctuation and capitals do not make another word.
    private static func letters(_ word: String) -> String { word.lowercased().filter { $0.isLetter || $0.isNumber } }

    private static let word = try? NSRegularExpression(pattern: #"\S+"#)

    private static func words(in text: String) -> [Word] {
        let source = text as NSString
        return (self.word?.matches(in: text, range: NSRange(location: 0, length: source.length)) ?? []).map {
            Word(text: source.substring(with: $0.range), range: $0.range)
        }
    }
}
