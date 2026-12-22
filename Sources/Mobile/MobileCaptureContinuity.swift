import Foundation

nonisolated extension MeetingSession {
    /// iPhone and iPad report a lost source only while the system holds the microphone of a
    /// recording that will continue.
    var isCapturePaused: Bool {
        self.events.last { $0.kind == .sourceLost || $0.kind == .sourceRecovered }?.kind == .sourceLost
    }

    /// Capture ended without Stop and nothing has been transcribed since, so the recording,
    /// not the transcription, is what was interrupted.
    var stoppedRecordingByItself: Bool {
        self.state == .interrupted
            && self.events.contains { $0.kind == .captureStoppedUnexpectedly }
            && !self.processingAttempts.contains { $0.stage != .pending }
    }
}
