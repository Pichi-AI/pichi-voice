import SwiftUI

/// Layout values the recording screen and a finished transcript share.
enum MobileMeetingPage {
    /// The reading column. Wider text is harder to follow on an iPad.
    static let readingWidth: CGFloat = 720
}

/// The words of a recording from Stop until its finished page can show them.
struct MobileStoppedText: Equatable {
    /// All the recorded words as the dictionary writes them, and what goes on writing them so.
    struct Written: Equatable {
        let heard: MeetingLiveTranscriptSnapshot
        let text: MeetingLiveTranscriptSnapshot
        let words: MobileLiveWords

        static func == (left: Self, right: Self) -> Bool {
            left.words === right.words && left.heard == right.heard && left.text == right.text
        }
    }

    let sessionID: MeetingSessionID
    var live: MeetingLiveTranscriptSnapshot
    var written: Written?
    /// The recording as its own page shows it before it is saved. The page opens with all the words, and who said
    /// the last of them follows there.
    var page: MeetingSession?

    /// The newest text wins. An emptied one does not take the words away.
    static func following(_ previous: Self?, live: MeetingLiveTranscriptSnapshot, of id: MeetingSessionID) -> Self? {
        let kept = previous.flatMap { $0.sessionID == id ? $0 : nil }
        guard live.hasText else { return kept }
        var next = kept ?? .init(sessionID: id, live: live)
        next.live = live
        return next
    }

    /// Work that takes longer is told on its own page. With all the words there is nothing to tell for a while.
    var longestWait: Duration { self.page == nil ? .seconds(2) : .seconds(20) }

    /// The recording with every word that was heard. Words that nobody was named for yet go on with the speaker before
    /// them. This value is only shown: it is never saved, copied or sent out.
    static func page(
        of session: MeetingSession, heard: MeetingLiveTranscriptSnapshot, written: MeetingLiveTranscriptSnapshot, lasted: TimeInterval
    ) -> MeetingSession {
        var page = session
        page.endedAt = session.endedAt ?? session.startedAt.addingTimeInterval(lasted)
        // The finished transcription is another text and takes the place of this one.
        page.processingAttempts = []
        let known = Set(heard.utterances.map(\.id))
        let texts = Dictionary(written.utterances.map { ($0.id, $0.text) }, uniquingKeysWith: { first, _ in first })
        for index in page.transcriptSegments.indices where known.contains(page.transcriptSegments[index].id) {
            // A row that is gone was taken in by the word before it.
            page.transcriptSegments[index].correctWords(texts[page.transcriptSegments[index].id] ?? "")
        }
        for (source, draft) in written.partials.sorted(by: { $0.value.start < $1.value.start }) {
            let kind: MeetingAudioTrackKind = source == .you ? .microphone : .applicationAudio
            guard let track = page.audioTracks.first(where: { $0.kind == kind }),
                  // The recording can already hold these words, a moment before the live text says so.
                  !page.transcriptSegments.contains(where: {
                      $0.id == draft.id || $0.sourceTrackID == track.id && !$0.isEcho && !known.contains($0.id) && $0.end.seconds > draft.start
                  }) else { continue }
            let before = page.transcriptSegments.last {
                $0.sourceTrackID == track.id && !$0.isEcho && $0.hasReadableContent && $0.start.seconds <= draft.start
            }
            var last = MeetingTranscriptSegment(
                id: draft.id,
                start: .init(value: Int64(draft.start * 1000), timescale: 1000),
                end: .init(value: Int64(max(draft.start, draft.end ?? lasted) * 1000), timescale: 1000),
                sourceTrackID: track.id,
                speakerID: before?.speakerID,
                text: draft.text,
                revision: 0,
                // Words of another standing would open a paragraph of their own and join it only when saved.
                status: before?.status ?? .final,
                overlap: before?.overlap ?? .none,
                completeness: before?.completeness ?? .complete
            )
            last.attributionState = before?.attributionState
            last.speakerAttribution = before?.speakerAttribution
            last.containsPrivacyReplacement = draft.containsPrivacyReplacement ? true : nil
            page.transcriptSegments.append(last)
        }
        return page
    }

    /// What the page still waits for.
    enum Wait: Hashable {
        case capture, processing, words, over

        init(_ id: MeetingSessionID, in state: MeetingCoordinatorState) {
            switch state {
            case .stopping(id): self = .capture
            case .processing(id, _): self = .processing
            case .completed(id): self = .words
            default: self = .over
            }
        }
    }

    /// The wait begins anew when the page opens.
    struct Stay: Hashable {
        let wait: Wait
        let isOpen: Bool
    }

    /// One reading of the words for the page.
    struct Reading: Hashable {
        let sessionID: MeetingSessionID
        let revision: UInt64
    }

    var reading: Reading? { self.written == nil ? nil : .init(sessionID: self.sessionID, revision: self.live.revision) }
}

extension MeetingSession {
    /// A recording can be renamed while its page still shows the text since Stop.
    func titled(as newer: MeetingSession?) -> MeetingSession {
        guard let newer, newer.id == self.id else { return self }
        var session = self
        session.title = newer.title
        session.defaultTitleBase = newer.defaultTitleBase
        session.automaticTitle = newer.automaticTitle
        session.generatedTitle = newer.generatedTitle
        return session
    }
}

/// Where the live text was being read. Without a time it is at the newest words.
struct MobileReadingPlace: Equatable {
    let sessionID: MeetingSessionID
    let start: TimeInterval?

    func paragraph(in paragraphs: [MeetingTranscriptExporter.DisplayParagraph]) -> MeetingTranscriptSegmentID? {
        guard let start else { return paragraphs.last?.id }
        return (paragraphs.last { $0.firstSegment.start.seconds <= start } ?? paragraphs.first)?.id
    }
}

/// The single explanation above Stop.
enum MobileRecordingNotice: Equatable {
    /// The system holds the microphone for now.
    case paused
    /// Live text is unavailable or lags behind.
    case captions(String)
    /// The selected model falls behind on this device, and another one would not.
    case slowModel(quicker: String)
    /// The device saves its battery, so words come after each phrase. Told only before the first words.
    case waitsForPhrases
    /// When speaker names appear, told only before the first words.
    case speakerLabels(whileRecording: Bool)

    static func current(
        isPaused: Bool,
        availability: MeetingLiveAvailability,
        hasText: Bool,
        quickerModel: String? = nil,
        waitsForPhrases: Bool = false,
        speakerLabels: MeetingSpeakerProcessingMode?,
        isCompactHeight: Bool,
        showsContent: Bool
    ) -> MobileRecordingNotice? {
        if isPaused { return .paused }
        guard showsContent else { return nil }
        switch availability {
        case let .unavailable(reason), let .degraded(reason): return .captions(reason)
        case .available: break
        }
        if let quickerModel, !isCompactHeight { return .slowModel(quicker: quickerModel) }
        guard !hasText, !isCompactHeight else { return nil }
        if waitsForPhrases { return .waitsForPhrases }
        guard let speakerLabels else { return nil }
        return .speakerLabels(whileRecording: speakerLabels == .streaming)
    }
}
