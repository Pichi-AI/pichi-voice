import SwiftUI

/// The words of a running recording as the dictionary writes them. Only what is shown changes: the text heard so far, and
/// everything that reads it, stays as recognized until the recording ends.
actor MobileLiveWords {
    private let correction: Task<MobileWordDictionary.LiveCorrection, Never>?
    /// Finished turns do not change, so each is looked at once.
    private var written: [UUID: (heard: String, text: String)] = [:]

    /// Without a dictionary, and for a recording that is cleaned up, the text stays. A dictionary could write a name back that
    /// was hidden only by a misspelling.
    @MainActor init(for session: MeetingSession, dictionary: MobileWordDictionary) {
        self.correction = session.piiRedactionEnabled == true ? nil : dictionary.liveCorrection(languageCode: session.languageCode)
    }

    /// Nothing when newer text came while this one waited for its turn. One that was begun is finished, so a slow device
    /// still shows progress.
    func written(_ heard: MeetingLiveTranscriptSnapshot) async -> MeetingLiveTranscriptSnapshot? {
        let correct = await self.correction?.value
        guard !Task.isCancelled else { return nil }
        guard let correct else { return heard }
        var snapshot = heard, known: [UUID: (heard: String, text: String)] = [:]
        let texts = heard.utterances.map(\.text)
        for (index, turn) in heard.utterances.enumerated() {
            let text = self.written[turn.id].flatMap { $0.heard == turn.text ? $0.text : nil }
                ?? correct(turn.text, Array(texts[..<index].suffix(40)), false)
            known[turn.id] = (turn.text, text)
            snapshot.utterances[index].text = text
        }
        self.written = known
        for (speaker, partial) in heard.partials {
            let text = correct(partial.text, texts.suffix(40), true)
            guard text != partial.text else { continue }
            snapshot.partials[speaker]?.text = text
            // It counted the letters that were heard.
            snapshot.partials[speaker]?.stableUTF16Count = nil
        }
        return snapshot
    }
}

/// The live text of the recording screen, written by the person's dictionary. The work stays off the main thread.
struct MobileLiveTranscript: View {
    let session: MeetingSession
    let snapshot: MeetingLiveTranscriptSnapshot
    let pending: MeetingPendingSpeechSnapshot
    /// Every recorded word is on the page. It follows the text, not recognition, which is a little ahead.
    @Binding var isComplete: Bool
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
                guard let written = await words.written(self.snapshot).map({ Self.numbered($0, isWritten: true) }),
                      written.revision >= self.shown?.revision ?? 0 else { return }
                self.shown = written
                self.isComplete = written.endsRecording
            }
    }

    /// The list draws a text only when its number changes, so the heard and the written one may not share a number.
    static func numbered(_ snapshot: MeetingLiveTranscriptSnapshot, isWritten: Bool) -> MeetingLiveTranscriptSnapshot {
        var numbered = snapshot
        numbered.revision = snapshot.revision * 2 + (isWritten ? 1 : 0)
        return numbered
    }
}
