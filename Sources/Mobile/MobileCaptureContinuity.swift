import Foundation

nonisolated extension MeetingSession {
    /// iPhone and iPad report a lost source only while the system holds the microphone of a
    /// recording that will continue.
    var isCapturePaused: Bool {
        self.events.last { $0.kind == .sourceLost || $0.kind == .sourceRecovered }?.kind == .sourceLost
    }
}

extension MeetingSessionCoordinator {
    /// The recording goes on, but nothing is captured until the system returns its microphone.
    var isCapturePaused: Bool {
        self.isRecording && self.activeSession?.isCapturePaused == true
    }
}
