import Combine
import SwiftUI

/// The recording screen keeps the display on only while it shows live captions, which a streaming
/// recording does from its start, before the first word. Background audio keeps capture running
/// with the screen off, so a recording without captions, with a concealed transcript, in the
/// background or after it ends leaves the idle timer to the system.
@MainActor
final class MobileRecordingScreenAwake: ObservableObject {
    struct Inputs: Equatable {
        var isVisible: Bool
        var isActive: Bool
        var isRecording: Bool
        var showsTranscript: Bool
        var captions: MeetingLiveAvailability
    }

    /// Degraded captions still show text with a note; unavailable ones show none.
    nonisolated static func keepsScreenOn(_ inputs: Inputs) -> Bool {
        guard inputs.isVisible, inputs.isActive, inputs.isRecording, inputs.showsTranscript else { return false }
        if case .unavailable = inputs.captions { return false }
        return true
    }

    private let registry: MobileScreenAwakeRegistry
    private var token: UUID?
    /// The screen's own lifetime, so an update that arrives after it left cannot hold again.
    var isVisible = false

    var isKeepingScreenOn: Bool { token != nil }

    init(registry: MobileScreenAwakeRegistry) {
        self.registry = registry
    }

    /// Releases only this owner's token, so restricted mode keeps its own hold.
    func update(_ inputs: Inputs) {
        let keepsOn = Self.keepsScreenOn(inputs)
        if keepsOn, token == nil {
            token = registry.acquire()
        } else if !keepsOn, let token {
            self.token = nil
            registry.release(token)
        }
    }
}

/// Feeds the recording screen's visibility, scene phase, capture state and caption
/// availability to one owner. Disappearing is the last update and always releases.
struct MobileRecordingScreenAwakeModifier: ViewModifier {
    @ObservedObject var coordinator: MeetingSessionCoordinator
    let showsTranscript: Bool
    @StateObject private var awake: MobileRecordingScreenAwake
    @Environment(\.scenePhase) private var scenePhase

    init(coordinator: MeetingSessionCoordinator, showsTranscript: Bool, registry: MobileScreenAwakeRegistry) {
        self.coordinator = coordinator
        self.showsTranscript = showsTranscript
        _awake = StateObject(wrappedValue: MobileRecordingScreenAwake(registry: registry))
    }

    private var inputs: MobileRecordingScreenAwake.Inputs {
        .init(isVisible: awake.isVisible, isActive: scenePhase == .active, isRecording: coordinator.isRecording,
              showsTranscript: showsTranscript, captions: coordinator.liveTranscript.availability)
    }

    func body(content: Content) -> some View {
        content
            .onAppear { awake.isVisible = true; awake.update(inputs) }
            .onChange(of: MobileRecordingScreenAwake.keepsScreenOn(inputs)) { awake.update(inputs) }
            // SwiftUI drops onChange actions beyond a few per frame and never replays them. Every
            // coordinator publication therefore applies the latest inputs again on the next main turn.
            .onReceive(coordinator.objectWillChange.receive(on: DispatchQueue.main)) { _ in awake.update(inputs) }
            .onDisappear { awake.isVisible = false; awake.update(inputs) }
    }
}

extension View {
    func mobileRecordingScreenAwake(coordinator: MeetingSessionCoordinator, showsTranscript: Bool,
                                    registry: MobileScreenAwakeRegistry = .shared) -> some View {
        modifier(MobileRecordingScreenAwakeModifier(coordinator: coordinator, showsTranscript: showsTranscript,
                                                    registry: registry))
    }
}
