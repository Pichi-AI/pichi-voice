#if os(macOS)
import Combine
import Foundation

/// One immutable review of the three rows, including the specific devices behind their labels.
/// Missing a requested source never changes its meaning to "off" or "all apps".
@MainActor
struct MeetingRecordingSelection: Equatable {
    let microphone: MeetingMicrophoneIdentity?
    let audio: MeetingRecordingSource?
    let video: MeetingVideoWindow?
    let quality: MeetingVideoQuality

    init?(draft: MeetingTranscriptionSetupDraft, microphoneOff: Bool, microphones: [MeetingMicrophoneOption],
          applications: [MeetingApplicationOption], video: MeetingVideoWindow?, quality: MeetingVideoQuality) {
        if microphoneOff {
            guard video?.screenTarget != nil else { return nil }
            self.microphone = nil
        } else {
            guard let microphone = microphones.first(where: { $0.id == draft.selectedMicrophoneID })?.identity,
                  !microphone.captureDeviceID.isEmpty else { return nil }
            self.microphone = microphone
        }
        if draft.mode == .inRoom {
            self.audio = nil
        } else if draft.applicationAudioScope == .systemAudio || draft.mode == .systemAudio {
            self.audio = .systemAudio
        } else {
            guard let selected = applications.first(where: { $0.id == draft.selectedApplicationID })?.identity else { return nil }
            if microphoneOff, selected.capturesAllInstances == true {
                // The movie runtime accepts one concrete process. Never guess between copies.
                let matches = applications.filter {
                    $0.identity.bundleIdentifier == selected.bundleIdentifier && ($0.identity.processID ?? 0) > 1
                }
                guard matches.count == 1, let match = matches.first else { return nil }
                self.audio = .init(application: match.identity)
            } else {
                self.audio = .init(application: selected)
            }
        }
        self.video = video
        self.quality = quality
    }

    var warnsAboutCallMute: Bool { self.microphone != nil && self.audio == nil && self.video != nil }

    /// The existing meeting coordinator owns every microphone recording, including
    /// room + screen. It retains call mute, transcription, calendar and speaker handling.
    var movieWithoutMicrophone: MeetingScreenRecorder.Request? {
        guard self.microphone == nil, let video else { return nil }
        let sound: MeetingApplicationAudioSource?
        switch self.audio {
        case nil: sound = nil
        case .systemAudio: sound = .systemAudio
        case let .application(bundle, pid, name):
            guard let pid, pid > 1 else { return nil }
            sound = .application(.init(bundleIdentifier: bundle, processID: pid, displayName: name))
        case .automatic, .allInstances: return nil
        }
        return .init(video: video, sound: sound, microphone: nil, quality: self.quality)
    }
}

extension MeetingSetupReadiness {
    /// What an access button can repair for the inputs that are switched on. Nil hides the button.
    func accessIssue(microphoneOff: Bool) -> SourceIssue? {
        guard microphoneOff else { return self.repairIssue }
        return self.showScreenRecordingSettingsAction ? .screenSettings : nil
    }

    /// Repair only the enabled input. In particular, a missing microphone permission
    /// must never take precedence over screen access when the microphone is off.
    @MainActor func repairAccess(microphoneOff: Bool, repair: () -> Void, screen: () -> Void) {
        if microphoneOff {
            if self.showScreenRecordingSettingsAction { screen() }
        } else {
            repair()
        }
    }
}

/// The page owns this timer. No screen, audio, permission prompt or writer is
/// started while the user is counting down or cancelling.
@MainActor
final class MeetingRecordingCountdown: ObservableObject {
    @Published private(set) var seconds: Int?
    private var pending: Task<Void, Never>?
    private let tick: @Sendable () async throws -> Void

    init(tick: @escaping @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(1)) }) {
        self.tick = tick
    }

    func begin(delay: Int, admitted: @escaping @MainActor () -> Bool, start: @escaping @MainActor () -> Void) {
        guard self.pending == nil, admitted() else { return }
        guard delay > 0 else { start(); return }
        self.seconds = delay
        self.pending = Task { [weak self, tick] in
            for remaining in (0..<delay).reversed() {
                do { try await tick() } catch {
                    if !Task.isCancelled { self?.cancel() }
                    return
                }
                guard !Task.isCancelled, let self else { return }
                guard admitted() else { self.cancel(); return }
                if remaining > 0 { self.seconds = remaining }
            }
            guard !Task.isCancelled, let self else { return }
            self.pending = nil
            self.seconds = nil
            start()
        }
    }

    func cancel() {
        self.pending?.cancel()
        self.pending = nil
        self.seconds = nil
    }
}
#endif
