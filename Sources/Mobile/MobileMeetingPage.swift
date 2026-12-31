import SwiftUI

/// Layout values the recording screen and a finished transcript share.
enum MobileMeetingPage {
    /// The reading column. Wider text is harder to follow on an iPad.
    static let readingWidth: CGFloat = 720

    /// What still happens after Stop. The words are there first, the speakers of the last ones follow.
    static func finishingText(hasAllWords: Bool, hasText: Bool, namesSpeakers: Bool) -> String {
        guard hasAllWords, hasText else { return AppLocalization.text("Finishing recording…") }
        return AppLocalization.text(namesSpeakers ? "All the text is here. Checking who said the last words…" : "All the text is here. Saving…")
    }
}

/// The words of a recording from Stop until its finished page can show them.
struct MobileStoppedText: Equatable {
    /// Finishing takes well under a second when the words were recognized during the recording. Work that
    /// takes longer is told on its own page, where the next recording can start.
    static let longestWait: Duration = .seconds(2)

    let sessionID: MeetingSessionID
    var live: MeetingLiveTranscriptSnapshot

    /// The newest text wins. An emptied one does not take the words away.
    static func following(_ previous: Self?, live: MeetingLiveTranscriptSnapshot, of id: MeetingSessionID) -> Self? {
        live.hasText ? .init(sessionID: id, live: live) : previous.flatMap { $0.sessionID == id ? $0 : nil }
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
    /// When speaker names appear, told only before the first words.
    case speakerLabels(whileRecording: Bool)

    static func current(
        isPaused: Bool,
        availability: MeetingLiveAvailability,
        hasText: Bool,
        quickerModel: String? = nil,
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
        guard let speakerLabels, !hasText, !isCompactHeight else { return nil }
        return .speakerLabels(whileRecording: speakerLabels == .streaming)
    }
}
