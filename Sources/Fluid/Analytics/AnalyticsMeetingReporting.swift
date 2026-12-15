import Foundation
import PichiCallObservation

nonisolated enum AnalyticsMeetingApp {
    static var registeredModuleIDs: Set<String> {
        Set(MeetingCommunicationModuleHost.snapshot.registrations.map(\.module.descriptor.id))
    }

    static func reported(_ moduleID: String?, registered: Set<String>) -> String {
        guard let moduleID else { return "none" }
        return registered.contains(moduleID) ? moduleID : "other"
    }
}

extension AnalyticsMeetingPrompt {
    init(
        moduleID: String?,
        detection: AnalyticsMeetingDetection,
        kind: AnalyticsMeetingPromptKind,
        outcome: AnalyticsMeetingPromptOutcome,
        registered: Set<String>
    ) {
        let meetingApp = moduleID.map { AnalyticsMeetingApp.reported($0, registered: registered) } ?? "other"
        self.init(meetingApp: meetingApp, detection: detection, kind: kind, outcome: outcome)
    }
}

extension AnalyticsMeetingRecording {
    init(_ facts: MeetingRecordingFacts, stop: MeetingRecordingStopKind, mute: MeetingRecordingMuteFacts, registered: Set<String>) {
        self.init(
            meetingApp: AnalyticsMeetingApp.reported(facts.communicationModuleID, registered: registered),
            captureMode: AnalyticsMeetingCaptureMode(facts.mode),
            duration: facts.duration.map(AnalyticsMeetingDuration.init(seconds:)),
            stopKind: AnalyticsMeetingStopKind(stop),
            muteSync: mute.followsCallMicrophone,
            muteObservation: AnalyticsMeetingMuteObservation(mute.observation),
            callMuteSeen: mute.callMuteSeen,
            manualMuteUsed: mute.manualMuteUsed
        )
    }
}

extension AnalyticsMeetingProcessing {
    init(
        _ facts: MeetingRecordingFacts,
        outcome: MeetingProcessingOutcome,
        stage: MeetingProcessingStage,
        trigger: MeetingProcessingTrigger,
        registered: Set<String>
    ) {
        self.init(
            meetingApp: AnalyticsMeetingApp.reported(facts.communicationModuleID, registered: registered),
            captureMode: AnalyticsMeetingCaptureMode(facts.mode),
            duration: facts.duration.map(AnalyticsMeetingDuration.init(seconds:)),
            outcome: AnalyticsMeetingProcessingOutcome(outcome),
            stage: AnalyticsMeetingProcessingStage(stage),
            trigger: AnalyticsMeetingProcessingTrigger(trigger)
        )
    }
}

extension AnalyticsMeetingCaptureMode {
    init(_ mode: MeetingCaptureMode) {
        switch mode {
        case .onlineCall: self = .onlineCall
        case .systemAudio: self = .systemAudio
        case .inRoom: self = .inRoom
        }
    }
}

extension AnalyticsMeetingStopKind {
    init(_ stop: MeetingRecordingStopKind) {
        switch stop {
        case .stopped: self = .stopped
        case .stopFailed: self = .stopFailed
        case .unexpected: self = .unexpected
        }
    }
}

extension AnalyticsMeetingMuteObservation {
    init(_ observation: MeetingCallMuteObservation) {
        switch observation {
        case .off: self = .off
        case .notBound: self = .notBound
        case .bound: self = .bound
        }
    }
}

extension AnalyticsMeetingProcessingOutcome {
    init(_ outcome: MeetingProcessingOutcome) {
        switch outcome {
        case .completed: self = .completed
        case .failed: self = .failed
        case .cancelled: self = .cancelled
        case .partial: self = .partial
        case .superseded: self = .superseded
        }
    }
}

extension AnalyticsMeetingProcessingStage {
    init(_ stage: MeetingProcessingStage) {
        switch stage {
        case .pending: self = .pending
        case .saving: self = .saving
        case .identifyingSpeakers: self = .identifyingSpeakers
        case .transcribing: self = .transcribing
        case .finalizing: self = .finalizing
        case .completed: self = .completed
        }
    }
}

extension AnalyticsMeetingProcessingTrigger {
    init(_ trigger: MeetingProcessingTrigger) {
        switch trigger {
        case .afterRecording: self = .afterRecording
        case .retry: self = .retry
        }
    }
}

extension AnalyticsService {
    func recordMeetingActivity(_ report: MeetingActivityReport, registered: Set<String> = AnalyticsMeetingApp.registeredModuleIDs) {
        switch report {
        case let .recordingFinished(facts, stop, mute):
            self.recordMeetingRecordingFinished(AnalyticsMeetingRecording(facts, stop: stop, mute: mute, registered: registered))
        case let .processingFinished(facts, outcome, stage, trigger):
            self.recordMeetingProcessingFinished(AnalyticsMeetingProcessing(
                facts,
                outcome: outcome,
                stage: stage,
                trigger: trigger,
                registered: registered
            ))
        }
    }
}
