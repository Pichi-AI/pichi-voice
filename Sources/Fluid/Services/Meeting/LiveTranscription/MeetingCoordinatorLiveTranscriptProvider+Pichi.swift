import Combine
import Foundation

/// Only a stream admitted during recording may drain the last privacy-filtered publication.
/// Keep that snapshot with the subscriber, never in a cache accessible to later connections.
@MainActor
final class MeetingLiveSubscription {
    private weak var coordinator: MeetingSessionCoordinator?
    private let profile = PrivateProfileStorage.current
    private let sessionID: UUID?
    private var final: MeetingLiveTranscriptReading?
    private var observation: AnyCancellable?

    init(coordinator: MeetingSessionCoordinator) {
        self.coordinator = coordinator
        self.sessionID = coordinator.liveTranscriptReading.sessionID
        guard let sessionID else { return }
        self.observation = coordinator.finalLiveTranscript.sink { [weak self] id, snapshot in
            guard id == sessionID else { return }
            self?.final = .init(sessionID: id, snapshot: snapshot, endsStream: true)
        }
    }

    func read() -> MeetingLiveTranscriptReading {
        guard PrivateProfileStorage.acceptsNewWork, PrivateProfileStorage.isReadable(self.profile),
              let sessionID else { return .idle }
        if let final { return final }
        guard let coordinator, coordinator.activeSession?.id == sessionID,
              coordinator.activeSession?.isLocalContentConcealed == false,
              coordinator.isRecording || coordinator.state == .stopping(sessionID) else { return .idle }
        return .init(sessionID: sessionID, snapshot: coordinator.liveTranscript)
    }
}
