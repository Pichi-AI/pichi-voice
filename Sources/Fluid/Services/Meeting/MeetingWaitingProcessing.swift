import Foundation

/// Meetings whose transcription stepped aside for a live recording. Their audio and saved steps stay
/// on disk; the coordinator continues them, oldest first, once the microphone is free again.
nonisolated struct MeetingWaitingProcessing: Equatable, Sendable {
    struct Entry: Equatable, Sendable {
        let sessionID: MeetingSessionID
        /// Set only when the interrupted run was changing the transcript's language.
        let languageCode: String?
    }

    /// One continued transcription, with the meeting whose result was on the coordinator before it.
    struct Resumed: Equatable, Sendable {
        let sessionID: MeetingSessionID
        let finishedSessionID: MeetingSessionID?
    }

    private(set) var entries: [Entry] = []

    /// The last meeting that failed and that the queue went on without, until the next recording. A kiosk has no
    /// history that would show it.
    var passedFailureID: MeetingSessionID?

    var isEmpty: Bool { self.entries.isEmpty }

    func contains(_ sessionID: MeetingSessionID) -> Bool {
        self.entries.contains { $0.sessionID == sessionID }
    }

    /// Asking again keeps the meeting's turn; a language chosen later replaces the earlier choice.
    mutating func add(_ entry: Entry) {
        guard let index = self.entries.firstIndex(where: { $0.sessionID == entry.sessionID }) else {
            self.entries.append(entry)
            return
        }
        if entry.languageCode != nil { self.entries[index] = entry }
    }

    mutating func remove(_ sessionID: MeetingSessionID) {
        self.entries.removeAll { $0.sessionID == sessionID }
        if self.passedFailureID == sessionID { self.passedFailureID = nil }
    }

    /// The meeting on the coordinator's active slot goes first: continuing another one would
    /// dismiss its recovery offer.
    func next(activeSessionID: MeetingSessionID?) -> Entry? {
        self.entries.first { $0.sessionID == activeSessionID } ?? self.entries.first
    }

    /// Something else holds the models or the microphone right now, so the same meeting is tried again later.
    static func isTemporaryRefusal(_ error: Error) -> Bool {
        if error is ASRActivityError || error is MeetingModelResidencyError { return true }
        guard let error = error as? MeetingCoordinatorError else { return false }
        switch error {
        case .activityInProgress, .maintenanceInProgress, .recordingAlreadyActive, .dictationActive, .summaryInProgress: return true
        case .featureDisabled, .noActiveMeeting, .noRecoverableAudio, .noCorrectionToUndo,
             .unsupportedRetranscriptionLanguage, .retainedTranscriptionDeferred: return false
        }
    }
}
