@testable import FluidVoice_Debug
import Foundation
import XCTest

@MainActor
final class AnalyticsMeetingReportingTests: XCTestCase {
    private let registered: Set<String> = ["zoom", "google-meet"]

    func testDurationBucketsHaveLowerInclusiveBoundaries() {
        let cases: [(TimeInterval, AnalyticsMeetingDuration)] = [
            (-5, .underOneMinute), (0, .underOneMinute), (59.9, .underOneMinute),
            (60, .oneToFiveMinutes), (299, .oneToFiveMinutes),
            (300, .fiveToFifteenMinutes), (900, .fifteenToThirtyMinutes), (1_800, .thirtyToSixtyMinutes),
            (3_600, .sixtyToHundredTwentyMinutes), (7_199, .sixtyToHundredTwentyMinutes),
            (7_200, .overHundredTwentyMinutes), (86_400, .overHundredTwentyMinutes),
        ]
        for (seconds, bucket) in cases {
            XCTAssertEqual(AnalyticsMeetingDuration(seconds: seconds), bucket, "\(seconds)s")
        }
    }

    func testOnlyRegisteredCallModulesAreSentByName() {
        XCTAssertEqual(AnalyticsMeetingApp.reported("zoom", registered: self.registered), "zoom")
        XCTAssertEqual(AnalyticsMeetingApp.reported("https://private.example/room", registered: self.registered), "other")
        XCTAssertEqual(AnalyticsMeetingApp.reported(nil, registered: self.registered), "none")
        XCTAssertTrue(AnalyticsMeetingApp.registeredModuleIDs.isSuperset(of: ["zoom", "google-meet", "yandex-telemost"]))
    }

    func testRecordingAndProcessingReportsMapToTheirEvents() {
        let facts = MeetingRecordingFacts(communicationModuleID: "google-meet", mode: .systemAudio, duration: 45 * 60)
        let mute = MeetingRecordingMuteFacts(followsCallMicrophone: true, observation: .notBound, callMuteSeen: false, manualMuteUsed: true)
        XCTAssertEqual(
            AnalyticsMeetingRecording(facts, stop: .unexpected, mute: mute, registered: self.registered),
            AnalyticsMeetingRecording(meetingApp: "google-meet", captureMode: .systemAudio, duration: .thirtyToSixtyMinutes,
                                      stopKind: .unexpected, muteSync: true, muteObservation: .notBound,
                                      callMuteSeen: false, manualMuteUsed: true)
        )
        let unknown = MeetingRecordingFacts(communicationModuleID: "unreviewed", mode: .inRoom, duration: nil)
        XCTAssertEqual(
            AnalyticsMeetingProcessing(unknown, outcome: .superseded, stage: .finalizing, trigger: .afterRecording,
                                       registered: self.registered),
            AnalyticsMeetingProcessing(meetingApp: "other", captureMode: .inRoom, duration: nil, outcome: .superseded,
                                       stage: .finalizing, trigger: .afterRecording)
        )
    }

    func testRecordingFactsComeFromTheSessionWithoutTitleOrApplicationName() {
        var session = MeetingSession(
            id: UUID(),
            configuration: MeetingCaptureConfiguration(
                mode: .onlineCall,
                title: "Private planning call",
                microphone: MeetingMicrophoneIdentity(captureDeviceID: "mic-1", displayName: "Private Mic")
            ),
            timebase: MeetingTimebaseMetadata(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1,
                                              firstPresentationTime: nil)
        )
        session.communicationModuleID = "zoom"
        XCTAssertEqual(MeetingRecordingFacts(session), MeetingRecordingFacts(communicationModuleID: "zoom", mode: .onlineCall, duration: nil))
        session.endedAt = session.startedAt.addingTimeInterval(90)
        XCTAssertEqual(try XCTUnwrap(MeetingRecordingFacts(session).duration), 90, accuracy: 0.001)
    }

    func testPromptReportsOneOutcomeForEachShownPrompt() {
        var state = MeetingPromptReportState()
        let browser = self.prompt(tier: .browserTier2, cta: .setup, moduleID: "google-meet")
        XCTAssertNil(state.close(episodeID: browser.episodeID, outcome: .dismissed, registered: self.registered),
                     "A prompt that was never shown reports nothing")

        state.show(browser)
        XCTAssertEqual(
            state.close(episodeID: browser.episodeID, outcome: .setup, registered: self.registered),
            AnalyticsMeetingPrompt(meetingApp: "google-meet", detection: .browser, kind: .setup, outcome: .setup)
        )
        XCTAssertNil(state.close(episodeID: browser.episodeID, outcome: .timedOut, registered: self.registered),
                     "The first close is the prompt's outcome")

        let native = self.prompt(tier: .nativeTier1, cta: .record, moduleID: nil)
        state.show(native)
        XCTAssertNil(state.close(episodeID: browser.episodeID, outcome: .replaced, registered: self.registered))
        XCTAssertEqual(
            state.close(episodeID: native.episodeID, outcome: .timedOut, registered: self.registered),
            AnalyticsMeetingPrompt(meetingApp: "other", detection: .app, kind: .record, outcome: .timedOut)
        )
    }

    func testFailedStartRemainsTheOutcomeUnlessALaterAttemptStarts() {
        var state = MeetingPromptReportState()
        let failed = self.prompt(tier: .nativeTier1, cta: .record, moduleID: "zoom")
        state.show(failed)
        state.noteStartFailed(episodeID: failed.episodeID)
        state.show(failed)
        XCTAssertEqual(state.close(episodeID: failed.episodeID, outcome: .dismissed, registered: self.registered)?.outcome,
                       .startFailed, "Showing the same prompt again keeps its failed start")

        let retried = self.prompt(tier: .nativeTier1, cta: .record, moduleID: "zoom")
        state.show(retried)
        state.noteStartFailed(episodeID: failed.episodeID)
        state.noteStartFailed(episodeID: retried.episodeID)
        XCTAssertEqual(state.close(episodeID: retried.episodeID, outcome: .started, registered: self.registered)?.outcome,
                       .started)
    }

    private func prompt(tier: MeetingDetectionTier, cta: MeetingAutoDetector.PromptCTA, moduleID: String?) -> MeetingAutoDetector.PromptRequest {
        MeetingAutoDetector.PromptRequest(
            episodeID: UUID(),
            bundleIdentifier: tier == .nativeTier1 ? "us.zoom.xos" : "com.google.Chrome",
            pid: 42,
            tier: tier,
            cta: cta,
            communicationModuleID: moduleID
        )
    }
}
