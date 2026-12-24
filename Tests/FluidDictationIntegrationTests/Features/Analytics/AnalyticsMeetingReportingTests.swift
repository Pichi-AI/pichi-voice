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
        let mute = MeetingRecordingMuteFacts(
            followsCallMicrophone: true,
            observation: .notBound,
            callMuteSeen: false,
            manualMuteUsed: true
        )
        XCTAssertEqual(
            AnalyticsMeetingRecording(facts, stop: .unexpected, mute: mute, registered: self.registered),
            AnalyticsMeetingRecording(
                meetingApp: "google-meet",
                captureMode: .systemAudio,
                duration: .thirtyToSixtyMinutes,
                stopKind: .unexpected,
                muteSync: true,
                muteObservation: .notBound,
                callMuteSeen: false,
                manualMuteUsed: true
            )
        )
        let unknown = MeetingRecordingFacts(communicationModuleID: "unreviewed", mode: .inRoom, duration: nil)
        XCTAssertEqual(
            AnalyticsMeetingProcessing(
                unknown,
                outcome: .superseded,
                stage: .finalizing,
                trigger: .afterRecording,
                registered: self.registered
            ),
            AnalyticsMeetingProcessing(
                meetingApp: "other",
                captureMode: .inRoom,
                duration: nil,
                outcome: .superseded,
                stage: .finalizing,
                trigger: .afterRecording
            )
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
            timebase: MeetingTimebaseMetadata(
                startedHostTime: 0,
                machTimebaseNumerator: 1,
                machTimebaseDenominator: 1,
                firstPresentationTime: nil
            )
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

    func testMeetingEventsAreReadyAtOnceAndPassTheUploadAllowlist() throws {
        let outbox = try AnalyticsTestOutbox()
        let database = outbox.database
        let monday = Date(timeIntervalSince1970: 1_736_121_600) // 2025-01-06 UTC
        try database.recordMeetingPromptClosed(
            AnalyticsMeetingPrompt(meetingApp: "zoom", detection: .app, kind: .record, outcome: .started), at: monday)
        try database.recordMeetingRecordingFinished(AnalyticsMeetingRecording(
            meetingApp: "google-meet", captureMode: .onlineCall, duration: .fifteenToThirtyMinutes, stopKind: .stopped,
            muteSync: true, muteObservation: .bound, callMuteSeen: true, manualMuteUsed: false), at: monday)
        try database.recordMeetingProcessingFinished(AnalyticsMeetingProcessing(
            meetingApp: "none", captureMode: .inRoom, duration: nil, outcome: .failed,
            stage: .identifyingSpeakers, trigger: .retry), at: monday)

        let batch = try outbox.uploadedBatch(at: monday.addingTimeInterval(1))
        XCTAssertEqual(batch.map { $0["event"] as? String }, [
            AnalyticsEvent.meetingPromptClosed.rawValue,
            AnalyticsEvent.meetingRecordingFinished.rawValue,
            AnalyticsEvent.meetingProcessingFinished.rawValue,
        ])
        let common: Set<String> = [
            "distinct_id", "platform", "$os", "app_version", "ram_gb", "chip", "schema_version",
            "$process_person_profile", "$geoip_disable", "$ip", "app_bundle_id", "app_product",
        ]
        let properties = try batch.map { try XCTUnwrap($0["properties"] as? [String: Any]) }
        XCTAssertEqual(Set(properties[0].keys).subtracting(common), ["meeting_app", "detection", "prompt_kind", "outcome"])
        XCTAssertEqual(properties[0]["meeting_app"] as? String, "zoom")
        XCTAssertEqual(properties[0]["detection"] as? String, "app")
        XCTAssertEqual(properties[0]["prompt_kind"] as? String, "record")
        XCTAssertEqual(properties[0]["outcome"] as? String, "started")
        XCTAssertEqual(Set(properties[1].keys).subtracting(common), [
            "meeting_app", "capture_mode", "duration_bucket", "stop_kind", "mute_sync", "mute_observation",
            "call_mute_seen", "manual_mute_used",
        ])
        XCTAssertEqual(properties[1]["meeting_app"] as? String, "google-meet")
        XCTAssertEqual(properties[1]["capture_mode"] as? String, "online_call")
        XCTAssertEqual(properties[1]["duration_bucket"] as? String, "15_30m")
        XCTAssertEqual(properties[1]["stop_kind"] as? String, "stopped")
        XCTAssertEqual(properties[1]["mute_sync"] as? Bool, true)
        XCTAssertEqual(properties[1]["mute_observation"] as? String, "bound")
        XCTAssertEqual(properties[1]["call_mute_seen"] as? Bool, true)
        XCTAssertEqual(properties[1]["manual_mute_used"] as? Bool, false)
        XCTAssertEqual(Set(properties[2].keys).subtracting(common), ["meeting_app", "capture_mode", "outcome", "stage", "trigger"],
                       "An unknown recording length is left out")
        XCTAssertEqual(properties[2]["meeting_app"] as? String, "none")
        XCTAssertEqual(properties[2]["capture_mode"] as? String, "in_room")
        XCTAssertEqual(properties[2]["outcome"] as? String, "failed")
        XCTAssertEqual(properties[2]["stage"] as? String, "identifying_speakers")
        XCTAssertEqual(properties[2]["trigger"] as? String, "retry")
    }

    func testCoordinatorReportsBecomeTheirMeetingEvents() throws {
        let outbox = try AnalyticsTestOutbox()
        let monday = Date(timeIntervalSince1970: 1_736_121_600) // 2025-01-06 UTC
        let facts = MeetingRecordingFacts(communicationModuleID: "zoom", mode: .onlineCall, duration: 20 * 60)
        let mute = MeetingRecordingMuteFacts(followsCallMicrophone: true, observation: .bound, callMuteSeen: true, manualMuteUsed: false)
        let reports: [MeetingActivityReport] = [
            .recordingFinished(facts, stop: .stopFailed, mute: mute),
            .processingFinished(facts, outcome: .completed, stage: .completed, trigger: .retry),
        ]
        for report in reports {
            try AnalyticsService.meetingEventWrite(for: report, registered: self.registered)(outbox.database, monday)
        }

        let batch = try outbox.uploadedBatch(at: monday.addingTimeInterval(1))
        XCTAssertEqual(batch.map { $0["event"] as? String }, [
            AnalyticsEvent.meetingRecordingFinished.rawValue,
            AnalyticsEvent.meetingProcessingFinished.rawValue,
        ])
        let properties = try batch.map { try XCTUnwrap($0["properties"] as? [String: Any]) }
        XCTAssertEqual(properties[0]["meeting_app"] as? String, "zoom")
        XCTAssertEqual(properties[0]["stop_kind"] as? String, "stop_failed")
        XCTAssertEqual(properties[0]["call_mute_seen"] as? Bool, true)
        XCTAssertEqual(properties[1]["duration_bucket"] as? String, "15_30m")
        XCTAssertEqual(properties[1]["outcome"] as? String, "completed")
        XCTAssertEqual(properties[1]["trigger"] as? String, "retry")
    }

    func testDetailedOptOutRemovesQueuedMeetingEvents() throws {
        let outbox = try AnalyticsTestOutbox()
        let database = outbox.database
        let firstDay = Date(timeIntervalSince1970: 1_735_689_600)
        try database.recordMeetingPromptClosed(
            AnalyticsMeetingPrompt(meetingApp: "zoom", detection: .app, kind: .record, outcome: .dismissed), at: firstDay)
        try database.recordMeetingProcessingFinished(AnalyticsMeetingProcessing(
            meetingApp: "zoom", captureMode: .onlineCall, duration: .underOneMinute, outcome: .completed,
            stage: .completed, trigger: .afterRecording), at: firstDay)

        try database.purgeAll()

        XCTAssertEqual(try outbox.events().map(\.name), [])
    }

    func testMeetingEventsFollowTheDetailedSwitch() async throws {
        let reports = try AnalyticsTestReports()
        let write: @Sendable (AnalyticsDatabase, Date) throws -> Void = { database, date in
            try database.recordMeetingPromptClosed(
                AnalyticsMeetingPrompt(meetingApp: "zoom", detection: .app, kind: .record, outcome: .dismissed), at: date)
        }
        let detailed = try reports.context(.detailed)
        try await reports.core(.daily).recordMeetingEvent(write, context: reports.context(.daily))
        try await reports.core(.detailed).recordMeetingEvent(write, context: detailed)
        XCTAssertEqual(try reports.queued(.daily), [], "The daily report never carries meetings")
        XCTAssertEqual(try reports.queued(.detailed), [AnalyticsEvent.meetingPromptClosed.rawValue])

        try await reports.setEnabled(false, for: .detailed)
        try await reports.core(.detailed).recordMeetingEvent(write, context: detailed)
        XCTAssertEqual(try reports.queued(.detailed), [])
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
