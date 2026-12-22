import Foundation

/// Translate presentation diagnostics without changing stored capture reasons or transcript data.
nonisolated enum MeetingUILocalization {
    static func captionAvailability(_ reason: String) -> String {
        let prefixes = [
            ("Buffered captions could not start: ", "Buffered captions could not start: %@"),
            ("Buffered captions could not load: ", "Buffered captions could not load: %@"),
            ("Live captions could not load: ", "Live captions could not load: %@"),
        ]
        for (prefix, format) in prefixes where reason.hasPrefix(prefix) {
            // The reason after the prefix is often a model's own message with a catalog translation.
            return AppLocalization.format(format, AppLocalization.text(String(reason.dropFirst(prefix.count))))
        }
        return AppLocalization.text(reason)
    }
}

extension MeetingLiveTranscriptSnapshot {
    /// Why words are missing, in the interface language. The page and the floating window say the same.
    nonisolated var availabilityNotice: String? {
        switch self.availability {
        case .available: nil
        case let .unavailable(reason), let .degraded(reason): MeetingUILocalization.captionAvailability(reason)
        }
    }
}
