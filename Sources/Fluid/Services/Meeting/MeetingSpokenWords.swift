import Foundation

/// The words of one paragraph and when each of them is said, for following the sound in the text.
nonisolated struct MeetingSpokenWords: Equatable, Sendable {
    typealias Paragraph = MeetingTranscriptExporter.DisplayParagraph
    typealias Plan = MeetingSegmentPlaybackPlan

    /// What is marked at once: a word, or a longer piece whose words have no times of their own.
    struct Word: Equatable, Sendable {
        let start: Double
        let place: NSRange
    }

    private struct Row: Equatable, Sendable {
        let start: Plan.Start
        let from: Double
        let to: Double
        let place: NSRange
        let isOneWord: Bool
    }

    /// The player rounds a moment that was asked for, and its word has to show all the same.
    private static let rounding = 0.01
    /// In a piece this short a guess by letters is as good as the times the models give.
    private static let shortPiece = 1.0
    private static let signs = CharacterSet(charactersIn: ".,:;!?…«»„“”\"'()[]-–—").union(.whitespacesAndNewlines)

    let words: [Word]
    private let rows: [Row]
    private let end: Double

    init(_ paragraph: Paragraph) {
        let text = paragraph.text as NSString
        let ranges = WordRowEdits.ranges(of: paragraph.segments.map(\.text), in: paragraph.text) ?? []
        var rows: [Row] = [], words: [Word] = [], previous: MeetingTranscriptSegment?
        for (segment, range) in zip(paragraph.segments, ranges) {
            defer { previous = segment }
            // A row emptied by a correction keeps its time, but there is nothing to show for it.
            guard !range.isEmpty else { continue }
            let place = NSRange(range, in: paragraph.text), pieces = Self.pieces(of: place, in: text)
            let row = Row(start: Plan.start(of: segment, after: previous), from: segment.start.seconds, to: segment.end.seconds,
                          place: place, isOneWord: pieces.count == 1)
            rows.append(row)
            for piece in row.to - row.from <= Self.shortPiece ? pieces : [place] {
                // A sign alone belongs to the word before it.
                guard let place = Self.withoutSigns(piece, in: text) else { continue }
                words.append(Word(start: Self.start(of: place, in: row).position, place: place))
            }
        }
        (self.rows, self.words, self.end) = (rows, words, Self.end(of: paragraph))
    }

    /// When each paragraph becomes the one being said, on the same terms as its words. Where every voice has a track of
    /// its own, two people often speak at once. Then the ends tell which paragraphs go on beside each other.
    static func places(of paragraphs: [Paragraph], withEnds: Bool = false) -> [Plan.Place] {
        paragraphs.map {
            .init(segmentID: $0.id, start: self.start(of: $0).position - self.rounding, end: withEnds ? self.end(of: $0) : nil)
        }
    }

    private static func end(of paragraph: Paragraph) -> Double {
        paragraph.segments.map(\.end.seconds).max() ?? paragraph.firstSegment.end.seconds
    }

    /// Where a paragraph is played from.
    static func start(of paragraph: Paragraph) -> Plan.Start {
        let first = paragraph.segments.first { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return Plan.start(of: first ?? paragraph.firstSegment, after: nil)
    }

    /// Whether the paragraph has begun and not ended yet, also while another voice speaks.
    func isSaid(at time: Double) -> Bool {
        self.words.first.map { $0.start <= time + Self.rounding } == true && time < self.end
    }

    /// The word being said. It stays through the silence after it.
    func place(at time: Double) -> NSRange? {
        (self.words.last { $0.start <= time + Self.rounding } ?? self.words.first)?.place
    }

    /// Where to play from to hear a word. In a row of several words that is a guess by its place in the row.
    func start(of word: NSRange) -> Plan.Start? {
        self.rows.first { word.location < $0.place.upperBound }.map { Self.start(of: word, in: $0) }
    }

    private static func start(of word: NSRange, in row: Row) -> Plan.Start {
        let part = Double(max(0, word.location - row.place.location)) / Double(row.place.length)
        guard part > 0, !row.isOneWord else { return row.start }
        return Plan.Start(position: max(row.start.position, row.from + (row.to - row.from) * part - Plan.lead))
    }

    private static func pieces(of place: NSRange, in text: NSString) -> [NSRange] {
        var pieces: [NSRange] = [], start = place.location
        while start < place.upperBound {
            let space = text.rangeOfCharacter(from: .whitespacesAndNewlines, range: NSRange(location: start, length: place.upperBound - start))
            let end = space.location == NSNotFound ? place.upperBound : space.location
            if end > start { pieces.append(NSRange(location: start, length: end - start)) }
            start = space.location == NSNotFound ? end : space.upperBound
        }
        return pieces
    }

    /// The marked place without the signs around it, nil when there is nothing else.
    private static func withoutSigns(_ place: NSRange, in text: NSString) -> NSRange? {
        let letters = self.signs.inverted, first = text.rangeOfCharacter(from: letters, range: place)
        guard first.location != NSNotFound else { return nil }
        return first.union(text.rangeOfCharacter(from: letters, options: .backwards, range: place))
    }
}
