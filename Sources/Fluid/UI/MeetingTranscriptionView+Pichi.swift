import AVFoundation
import Foundation

extension MeetingSetupReadiness {
    /// The first unavailable source owns both the instruction and its action.
    enum SourceIssue: Equatable {
        case requestMicrophone, microphoneSettings, restricted, unavailable
        case connectMicrophone, chooseMicrophone, screenSettings

        static func first(microphone: AVAuthorizationStatus, hasMicrophone: Bool, selected: Bool,
                          needsScreenAccess: Bool) -> Self? {
            switch microphone {
            case .notDetermined: return .requestMicrophone
            case .denied: return .microphoneSettings
            case .restricted: return .restricted
            case .authorized: break
            @unknown default: return .unavailable
            }
            if !hasMicrophone { return .connectMicrophone }
            if !selected { return .chooseMicrophone }
            return needsScreenAccess ? .screenSettings : nil
        }

        var message: String {
            switch self {
            case .requestMicrophone, .microphoneSettings: AppLocalization.text("Allow microphone access, then refresh sources.")
            case .restricted: AppLocalization.text("Microphone access is restricted by system policy.")
            case .unavailable: AppLocalization.text("Access unavailable")
            case .connectMicrophone: AppLocalization.text("Connect a microphone, then refresh sources.")
            case .chooseMicrophone: AppLocalization.text("Choose a microphone in Settings to continue.")
            case .screenSettings: AppLocalization.text("Allow Screen & System Audio access, then refresh sources.")
            }
        }

        var buttonTitle: String? {
            switch self {
            case .requestMicrophone, .microphoneSettings: AppLocalization.text("Allow microphone access")
            case .connectMicrophone, .chooseMicrophone: AppLocalization.text("Set up microphone…")
            case .screenSettings: AppLocalization.text("Allow meeting audio access")
            case .restricted, .unavailable: nil
            }
        }

        var symbol: String {
            switch self {
            case .requestMicrophone: "mic.fill"
            case .microphoneSettings, .screenSettings: "arrow.up.right"
            case .connectMicrophone, .chooseMicrophone, .restricted, .unavailable: "gearshape"
            }
        }

        func repair(requestMicrophone: () -> Void, microphoneSettings: () -> Void,
                    screenSettings: () -> Void, recordingSettings: () -> Void) {
            switch self {
            case .requestMicrophone: requestMicrophone()
            case .microphoneSettings: microphoneSettings()
            case .screenSettings: screenSettings()
            case .connectMicrophone, .chooseMicrophone: recordingSettings()
            case .restricted, .unavailable: break
            }
        }
    }

    var repairIssue: SourceIssue? {
        guard !self.isCheckingSources, self.activityReady else { return nil }
        return self.sourceIssue
    }
}

extension AppNavigationDestination {
    /// What the meeting page is asked to show for this destination. Nil leaves the page where it is.
    var meetingRoute: MeetingRoute? {
        switch self {
        case .meetingHome: .home
        case let .meeting(id): .meeting(id)
        default: nil
        }
    }
}

extension MeetingTranscriptionCanvasState {
    /// The title field this page offers.
    var editableTitleID: String? {
        switch self {
        case .setup: nil
        case let .recording(session, _, _), let .stopping(session, _, _), let .processing(session, _), let .result(session):
            session.editableTitleID
        case let .failed(session, _): session?.editableTitleID
        }
    }
}

/// What the coordinator works on by itself, read in one change so the page answers it in one order.
struct MeetingPageWork: Equatable {
    let resumed: MeetingWaitingProcessing.Resumed?
    let busySessionID: MeetingSessionID?
}

/// Pichi: where the page stands towards the meeting the coordinator is working on. After Stop the page
/// shows that meeting, and the person may leave it for the list, another meeting or a new recording
/// while it is transcribed. A page they left never comes back by itself.
struct MeetingPageFocus {
    let state: MeetingCoordinatorState
    /// The meetings whose pages the person left while they were stopping or processing, and those that
    /// continued by themselves. One that finished stays here while the next one starts behind the same page.
    var leftSessionIDs: Set<MeetingSessionID> = []
    /// Its transcription made room for a recording that is about to start.
    var isWaiting: (MeetingSessionID) -> Bool = { _ in false }

    /// The meeting being stopped or transcribed right now.
    var busySessionID: MeetingSessionID? {
        switch self.state {
        case let .stopping(id), let .processing(id, _): id
        case .idle, .preparing, .recording, .recordingDegraded, .completed, .interrupted, .failed: nil
        }
    }

    /// The meeting the coordinator is finishing or has just finished, whatever its outcome.
    var finishingSessionID: MeetingSessionID? {
        switch self.state {
        case let .stopping(id), let .processing(id, _), let .completed(id), let .interrupted(id): id
        case let .failed(id, _): id
        case .idle, .preparing, .recording, .recordingDegraded: nil
        }
    }

    /// The coordinator's meeting works or finished in the background of this page.
    var isLeft: Bool {
        guard let id = self.finishingSessionID else { return false }
        return self.leftSessionIDs.contains(id) || self.isWaiting(id)
    }

    /// Live capture always owns the page; its controls must stay within reach.
    var canNavigate: Bool {
        switch self.state {
        case .idle, .completed, .interrupted, .failed, .stopping, .processing: true
        case .preparing, .recording, .recordingDegraded: false
        }
    }

    /// What the coordinator's meeting is doing, for its row in the list.
    static func activityText(for id: MeetingSessionID, state: MeetingCoordinatorState, isWaiting: Bool) -> String? {
        switch state {
        case let .stopping(busy) where busy == id: return AppLocalization.text("Saving")
        case let .processing(busy, stage) where busy == id: return MeetingProcessingCanvas.title(for: stage)
        default: return isWaiting ? AppLocalization.text("Waiting") : nil
        }
    }

    /// The saved list with the live copy of the meeting still being finished, which history
    /// may not hold yet or may hold with an older title.
    static func listed(_ sessions: [MeetingSession], live: MeetingSession?, state: MeetingCoordinatorState) -> [MeetingSession] {
        guard let live, !live.isLocalContentConcealed,
              MeetingPageFocus(state: state).busySessionID == live.id else { return sessions }
        var listed = sessions
        if let index = listed.firstIndex(where: { $0.id == live.id }) {
            listed[index] = live
        } else {
            listed.insert(live, at: listed.firstIndex { $0.startedAt <= live.startedAt } ?? listed.endIndex)
        }
        return listed
    }
}
