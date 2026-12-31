import SwiftUI

/// The words of a running recording as the dictionary writes them. Only what is shown changes: the text heard so far, and
/// everything that reads it, stays as recognized until the recording ends.
actor MobileLiveWords {
    private let correction: Task<MobileWordDictionary.LiveRowCorrection, Never>?
    /// The words of an earlier paragraph do not change, so each paragraph is looked at once.
    private var written: [UUID: (heard: [String], rows: [String])] = [:]

    /// Without a dictionary, and for a recording that is cleaned up, the text stays. A dictionary could write a name back that
    /// was hidden only by a misspelling.
    @MainActor init(for session: MeetingSession, dictionary: MobileWordDictionary) {
        self.correction = session.piiRedactionEnabled == true ? nil : dictionary.liveRowCorrection(languageCode: session.languageCode)
    }

    /// Nothing when newer text came while this one waited for its turn. One that was begun is finished, so a slow device
    /// still shows progress.
    func written(_ heard: MeetingLiveTranscriptSnapshot) async -> MeetingLiveTranscriptSnapshot? {
        let correct = await self.correction?.value
        guard !Task.isCancelled else { return nil }
        guard let correct else { return heard }
        // A turn is often a single word, and a name of two words is known only by both. So a whole paragraph is read at once.
        var known: [UUID: (heard: [String], rows: [String])] = [:], texts: [UUID: String] = [:], lately: [String] = []
        for paragraph in Self.paragraphs(of: heard) {
            let rows = paragraph.rows.map(\.text), hasDraft = paragraph.rows.contains(where: \.isPartial)
            let earlier = self.written[paragraph.id].flatMap { !hasDraft && $0.heard == rows ? $0.rows : nil }
            let result = earlier ?? correct(rows, paragraph.text(), lately, hasDraft)
            if !hasDraft { known[paragraph.id] = (rows, result) }
            for (row, text) in zip(paragraph.rows, result) { texts[row.id] = text }
            lately = Array((lately + rows).suffix(40))
        }
        self.written = known
        var snapshot = heard
        for index in snapshot.utterances.indices { snapshot.utterances[index].text = texts[heard.utterances[index].id] ?? heard.utterances[index].text }
        // The word before has taken in the whole row.
        snapshot.utterances.removeAll { texts[$0.id]?.isEmpty == true }
        for (speaker, partial) in heard.partials {
            guard let text = texts[partial.id], text != partial.text else { continue }
            snapshot.partials[speaker]?.text = text
            // It counted the letters that were heard.
            snapshot.partials[speaker]?.stableUTF16Count = nil
            if text.isEmpty { snapshot.partials[speaker] = nil }
        }
        return snapshot
    }

    /// The paragraphs of the page. A draft goes on with the words before it, though nobody knows yet who says it.
    private static func paragraphs(of heard: MeetingLiveTranscriptSnapshot) -> [MeetingLiveCaptionParagraphs.Paragraph] {
        var rows = MeetingLiveBubbleComposer.rows(for: heard)
        for index in rows.indices where rows[index].isPartial {
            rows[index].participant = rows[..<index].last { !$0.isPartial && $0.speaker == rows[index].speaker }?.participant
        }
        return MeetingLiveCaptionParagraphs.compose(rows)
    }
}

/// The live text of the recording screen, written by the person's dictionary. The work stays off the main thread.
struct MobileLiveTranscript: View {
    let session: MeetingSession
    let snapshot: MeetingLiveTranscriptSnapshot
    let pending: MeetingPendingSpeechSnapshot
    /// Told when every recorded word is on the page. It follows the text, not recognition, which is a little ahead.
    var hasAllWords: (MobileStoppedText.Written) -> Void = { _ in }
    var dictionary: @MainActor () -> MobileWordDictionary = { .shared }
    /// Read once for a recording. The screen is drawn anew many times a second.
    @State private var words: MobileLiveWords?
    @State private var shown: MeetingLiveTranscriptSnapshot?

    var body: some View {
        // A new page shows what was heard until the first answer, and is never empty.
        MeetingLiveTranscriptScrollList(snapshot: self.shown ?? Self.numbered(self.snapshot, isWritten: false), pending: self.pending, documentStyle: true)
            .task(id: self.snapshot.revision) {
                let words = self.words ?? MobileLiveWords(for: self.session, dictionary: self.dictionary())
                self.words = words
                // Speech goes on while a text is looked at, and a late answer never replaces a newer one.
                let heard = self.snapshot
                guard let text = await words.written(heard) else { return }
                let written = Self.numbered(text, isWritten: true)
                guard written.revision >= self.shown?.revision ?? 0 else { return }
                self.shown = written
                if text.endsRecording { self.hasAllWords(.init(heard: heard, text: text, words: words)) }
            }
    }

    /// The list draws a text only when its number changes, so the heard and the written one may not share a number.
    static func numbered(_ snapshot: MeetingLiveTranscriptSnapshot, isWritten: Bool) -> MeetingLiveTranscriptSnapshot {
        var numbered = snapshot
        numbered.revision = snapshot.revision * 2 + (isWritten ? 1 : 0)
        return numbered
    }
}
