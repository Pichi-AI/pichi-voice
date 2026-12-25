import SwiftUI

/// Layout values the recording screen and a finished transcript share.
enum MobileMeetingPage {
    /// The reading column. Wider text is harder to follow on an iPad.
    static let readingWidth: CGFloat = 720
}

/// The single explanation above Stop.
enum MobileRecordingNotice: Equatable {
    /// The system holds the microphone for now.
    case paused
    /// Live text is unavailable or lags behind.
    case captions(String)
    /// When speaker names appear, told only before the first words.
    case speakerLabels(whileRecording: Bool)

    static func current(
        isPaused: Bool,
        availability: MeetingLiveAvailability,
        hasText: Bool,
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
        guard let speakerLabels, !hasText, !isCompactHeight else { return nil }
        return .speakerLabels(whileRecording: speakerLabels == .streaming)
    }
}
