import Foundation

/// Spreads a correction typed over a paragraph across the stored words the paragraph shows.
/// Every word keeps its identity, time and speaker; only the text of the corrected ones changes.
nonisolated enum MeetingTranscriptTextCorrection {
    typealias Paragraph = MeetingTranscriptExporter.DisplayParagraph

    /// `edit` was typed over a part of the paragraph that begins `start` UTF-16 units into it.
    static func edits(
        in paragraph: Paragraph, at start: Int, for edit: DictionaryInlineTextEdit, replacement: String
    ) throws -> [MeetingTranscriptTextEdit] {
        let text = paragraph.text as NSString
        let shown = NSRange(location: start, length: edit.sourceText.utf16.count)
        guard start >= 0, NSMaxRange(shown) <= text.length, text.substring(with: shown) == edit.sourceText else {
            throw MeetingDomainError.staleTranscriptEdit
        }
        let range = NSRange(location: start + edit.range.location, length: edit.range.length)
        let texts = try self.readable(self.texts(of: paragraph.segments.map(\.text), shownAs: paragraph.text, replacing: range, with: replacement))
        return zip(paragraph.segments, texts).filter { $0.text != $1 }.map {
            .init(segmentID: $0.id, text: $1, expectedRevision: $0.revision)
        }
    }

    /// Where places in the text of a paragraph are once some of its words were corrected: at the same words, so what is
    /// shown in parts is still divided there. A place inside the changed letters goes behind them.
    static func places(_ places: [Int], of old: Paragraph, in new: Paragraph) -> [Int] {
        let text = new.text as NSString
        guard let before = try? self.spans(of: old.segments.map(\.text), in: old.text as NSString),
              let after = try? self.spans(of: new.segments.map(\.text), in: text) else { return places.map { _ in text.length } }
        return places.map { place in
            guard let index = before.firstIndex(where: { NSMaxRange($0) > place }) else { return text.length }
            let inside = place - before[index].location
            guard inside > 0 else { return after[index].location }
            let word = Array(old.segments[index].text.utf16), changed = Array(new.segments[index].text.utf16)
            let head = zip(word, changed).prefix { $0 == $1 }.count
            let tail = zip(word.dropFirst(head).reversed(), changed.dropFirst(head).reversed()).prefix { $0 == $1 }.count
            let moved = inside <= head ? after[index].location + inside : NSMaxRange(after[index]) - min(word.count - inside, tail)
            return moved < text.length ? text.rangeOfComposedCharacterSequence(at: moved).location : text.length
        }
    }

    /// The same for a text stored as one line, as a file transcript is.
    static func text(for edit: DictionaryInlineTextEdit, replacement: String) throws -> String {
        try self.readable(self.texts(of: [edit.sourceText], shownAs: edit.sourceText, replacing: edit.range, with: replacement)).joined()
    }

    /// When each stored word of a paragraph was heard, at its place in the paragraph's text.
    static func wordTimes(of paragraph: Paragraph) -> TranscriptWordTimes {
        let text = paragraph.text as NSString
        guard let spans = try? self.spans(of: paragraph.segments.map(\.text), in: text) else {
            let end = paragraph.segments.map(\.end.seconds).max() ?? paragraph.firstSegment.end.seconds
            return TranscriptWordTimes(paragraph.text, parts: [
                .init(range: NSRange(location: 0, length: text.length), start: paragraph.firstSegment.start.seconds, end: end),
            ])
        }
        return TranscriptWordTimes(paragraph.text, parts: zip(spans, paragraph.segments).map {
            .init(range: $0, start: $1.start.seconds, end: $1.end.seconds)
        })
    }

    private static func readable(_ texts: [String]) throws -> [String] {
        guard texts.contains(where: MeetingTranscriptSegment.textContainsLexicalContent) else {
            throw MeetingDomainError.emptyTranscriptText
        }
        return texts
    }

    /// The new text of every stored word. `range` counts UTF-16 units of `text`, the paragraph that shows them.
    static func texts(of source: [String], shownAs text: String, replacing range: NSRange, with replacement: String) throws -> [String] {
        let text = text as NSString, spans = try self.spans(of: source, in: text)
        let affected = spans.indices.filter { NSIntersectionRange(spans[$0], range).length > 0 }
        guard let first = affected.first, let last = affected.last else { return source }
        guard first != last else { return self.replacing([(range, replacement)], in: source, spans: spans) }

        let byWord = self.replacing(self.wordChanges(in: text, range: range, replacement: replacement), in: source, spans: spans)
        let expected = text.replacingCharacters(in: range, with: replacement)
        guard self.words(in: self.joined(byWord)) != self.words(in: expected) else { return byWord }
        // Spread over the words, this text would gain or lose a space. The first word then takes all of it.
        let whole = NSUnionRange(range, spans[last])
        let rest = NSRange(location: NSMaxRange(range), length: NSMaxRange(whole) - NSMaxRange(range))
        return self.replacing([(whole, replacement + text.substring(with: rest))], in: source, spans: spans)
    }

    /// Words typed again unchanged at either end keep their own times. The words between them are matched
    /// one to one: extra new words join the last changed one, surplus old words are left empty.
    private static func wordChanges(in text: NSString, range: NSRange, replacement: String) -> [(range: NSRange, text: String)] {
        let old = self.wordRanges(in: text as String, range: range)
        let new = self.words(in: replacement)
        func isKept(_ range: NSRange, _ word: String) -> Bool { text.substring(with: range) == word }
        let leading = zip(old, new).prefix { isKept($0, $1) }.count
        let trailing = zip(old.dropFirst(leading).reversed(), new.dropFirst(leading).reversed()).prefix { isKept($0, $1) }.count
        let changed = old[leading..<(old.count - trailing)]
        let typed = Array(new[leading..<(new.count - trailing)])
        guard let last = changed.indices.last else {
            // Only added words: they join the word before them, or the one after them at the very beginning.
            guard !typed.isEmpty, let neighbor = leading > 0 ? old[leading - 1] : old.first else { return [] }
            let kept = text.substring(with: neighbor), added = typed.joined(separator: " ")
            return [(neighbor, leading > 0 ? kept + " " + added : added + " " + kept)]
        }
        return changed.indices.map { index in
            let place = index - leading
            guard place < typed.count else { return (changed[index], "") }
            return self.withoutKeptMarks(changed[index], index == last ? typed[place...].joined(separator: " ") : typed[place], in: text)
        }
    }

    /// Punctuation typed again unchanged around a word stays where it is stored.
    private static func withoutKeptMarks(_ range: NSRange, _ typed: String, in text: NSString) -> (range: NSRange, text: String) {
        let old = text.substring(with: range)
        let after = zip(old.dropFirst().reversed(), typed.reversed()).prefix { $0 == $1 && $0.isPunctuation }.count
        let before = zip(old.dropLast(after + 1), typed.dropLast(after)).prefix { $0 == $1 && $0.isPunctuation }.count
        let start = String(old.prefix(before)).utf16.count, end = String(old.suffix(after)).utf16.count
        return (NSRange(location: range.location + start, length: range.length - start - end), String(typed.dropFirst(before).dropLast(after)))
    }

    private static func replacing(_ changes: [(range: NSRange, text: String)], in source: [String], spans: [NSRange]) -> [String] {
        var result = source
        // From the end, so the positions of earlier changes in the same stored line stay valid.
        for change in changes.reversed() {
            var text = change.text
            for index in spans.indices {
                var part = NSIntersectionRange(spans[index], change.range)
                guard part.length > 0 else { continue }
                part.location -= spans[index].location
                let line = result[index] as NSString
                if text.isEmpty { part = self.withOneSpace(part, in: line) }
                result[index] = line.replacingCharacters(in: part, with: text)
                text = ""
            }
        }
        let emptied = result.indices.filter {
            result[$0] != source[$0] && result[$0].allSatisfy(\.isWhitespace)
        }
        for index in emptied { result[index] = "" }
        // The paragraph puts no space beside an empty word, so the first emptied one holds the space between its neighbors.
        for index in emptied {
            guard let next = result[(index + 1)...].first(where: { !$0.isEmpty }) else { break }
            result[index] = Paragraph.separator(after: result[..<index].last { !$0.isEmpty }, before: next)
        }
        return result
    }

    /// A word removed from the middle of a stored line takes one space with it.
    private static func withOneSpace(_ part: NSRange, in line: NSString) -> NSRange {
        func isSpace(_ location: Int) -> Bool {
            line.substring(with: NSRange(location: location, length: 1)).allSatisfy(\.isWhitespace)
        }
        if NSMaxRange(part) < line.length, isSpace(NSMaxRange(part)) {
            return NSRange(location: part.location, length: part.length + 1)
        }
        if part.location > 0, isSpace(part.location - 1) {
            return NSRange(location: part.location - 1, length: part.length + 1)
        }
        return part
    }

    /// Where the paragraph shows every stored word. The paragraph alone decides which of them get a space between.
    private static func spans(of source: [String], in text: NSString) throws -> [NSRange] {
        var location = 0
        return try source.map { word in
            guard !word.isEmpty else { return NSRange(location: location, length: 0) }
            let near = NSRange(location: location, length: min(word.utf16.count + 1, text.length - location))
            let span = text.range(of: word, options: .literal, range: near)
            guard span.location != NSNotFound else { throw MeetingDomainError.staleTranscriptEdit }
            location = NSMaxRange(span)
            return span
        }
    }

    private static func joined(_ texts: [String]) -> String {
        texts.indices.map { Paragraph.separator(after: $0 > 0 ? texts[$0 - 1] : nil, before: texts[$0]) + texts[$0] }.joined()
    }

    private static func words(in text: String) -> [String] { text.split(whereSeparator: \.isWhitespace).map(String.init) }

    private static func wordRanges(in text: String, range: NSRange) -> [NSRange] {
        guard let regex = try? NSRegularExpression(pattern: #"\S+"#) else { return [] }
        return regex.matches(in: text, range: range).map(\.range)
    }
}
