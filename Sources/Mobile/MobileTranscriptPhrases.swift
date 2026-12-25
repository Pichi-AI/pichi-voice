import Foundation

/// The phrases of one paragraph and when each of them is said, for following the sound in the text.
nonisolated struct MobileTranscriptPhrases: Equatable, Sendable {
    typealias Paragraph = MeetingTranscriptExporter.DisplayParagraph

    struct Phrase: Equatable, Sendable {
        let start: Double
        let place: NSRange
    }

    /// Recognition often hears a word a moment after it begins, so the sound starts a little earlier.
    static let lead = 0.1

    /// A little more than the lead, so a word that was asked for shows as the one being said.
    private static let ahead = Self.lead + 0.05

    /// When each paragraph becomes the one being said, on the same terms as its phrases.
    static func places(of paragraphs: [Paragraph]) -> [MeetingSegmentPlaybackPlan.Place] {
        paragraphs.map { .init(segmentID: $0.id, start: $0.firstSegment.start.seconds - Self.ahead) }
    }

    private struct Row: Equatable, Sendable {
        let start: Double
        let end: Double
        let place: NSRange
    }

    let phrases: [Phrase]
    private let rows: [Row]

    init(_ paragraph: Paragraph) {
        let ranges = WordRowEdits.ranges(of: paragraph.segments.map(\.text), in: paragraph.text) ?? []
        // A row emptied by a correction keeps its time, but there is nothing to show for it.
        self.rows = zip(paragraph.segments, ranges).filter { !$0.1.isEmpty }.map { segment, range in
            Row(start: segment.start.seconds, end: segment.end.seconds, place: NSRange(range, in: paragraph.text))
        }
        var phrases: [Phrase] = [], isOpen = false, end = 0.0
        for row in self.rows {
            let text = (paragraph.text as NSString).substring(with: row.place)
            // A sign alone belongs to the words before it.
            let isSign = !text.contains { $0.isLetter || $0.isNumber }
            if let phrase = phrases.last, isSign || (isOpen && row.start - end < MobileLocalAPISessionLog.phrasePause) {
                phrases[phrases.count - 1] = Phrase(start: phrase.start, place: phrase.place.union(row.place))
            } else {
                phrases.append(Phrase(start: row.start, place: row.place))
            }
            if !isSign || MobileLocalAPISessionLog.endsPhrase(text) { isOpen = !MobileLocalAPISessionLog.endsPhrase(text) }
            end = max(end, row.end)
        }
        self.phrases = phrases
    }

    /// The phrase being said. It stays through the silence after it.
    func place(at time: Double) -> NSRange? {
        let time = time + Self.ahead
        return (self.phrases.last { $0.start <= time } ?? self.phrases.first)?.place
    }

    /// When a word begins. In a row of several words that is a guess by its place in the row.
    func time(of word: NSRange) -> Double? {
        guard let row = self.rows.first(where: { word.location < $0.place.upperBound }) else { return nil }
        let part = Double(max(0, word.location - row.place.location)) / Double(row.place.length)
        return row.start + (row.end - row.start) * part - Self.lead
    }
}
