import Foundation

extension MeetingTranscriptionView {
    /// A running summary keeps the page on the meeting it reads, with the title it was given.
    /// A recording or its processing that starts meanwhile takes the page over, so its controls
    /// stay within reach and its own title stays editable.
    static func isHeldBySummary(isSummaryRunning: Bool, state: MeetingCoordinatorState) -> Bool {
        guard isSummaryRunning else { return false }
        switch state {
        case .idle, .completed, .interrupted, .failed: return true
        case .preparing, .recording, .recordingDegraded, .stopping, .processing: return false
        }
    }
}
