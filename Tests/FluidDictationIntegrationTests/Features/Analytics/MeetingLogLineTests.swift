@testable import FluidVoice_Debug
import Foundation
import XCTest

final class MeetingLogLineTests: XCTestCase {
    private let session = "0A1B2C3D-1111-2222-3333-444455556666"

    func testApprovedLinesKeepOnlyListedFields() {
        let cases: [(message: String, text: String, isFailure: Bool)] = [
            (
                "Meeting start outcome=failed mode=inRoom recordAgain=false errorCode=NSURLErrorDomain.-1009",
                "event=start outcome=failed mode=inRoom recordAgain=false error_domain=NSURLErrorDomain error_code=-1009",
                true
            ),
            (
                "Meeting start speech_deferred stage=models errorCode=NSPOSIXErrorDomain.2",
                "event=start_speech_deferred stage=models error_domain=NSPOSIXErrorDomain error_code=2",
                true
            ),
            (
                "Meeting processing outcome=completed session=\(self.session) stage=completed elapsedMs=1200 handbackMs=30",
                "event=processing outcome=completed session=0a1b2c3d stage=completed elapsedMs=1200 handbackMs=30",
                false
            ),
            (
                "Meeting capture_event kind=captureStoppedUnexpectedly track=microphone state=recordingDegraded",
                "event=capture_event kind=captureStoppedUnexpectedly track=microphone state=recordingDegraded",
                false
            ),
            (
                "Meeting live transcript coverage incomplete reason=withheld_live_frames track=\(self.session)",
                "event=live_transcript_coverage_incomplete reason=withheld_live_frames",
                false
            ),
            ("Meeting mute_observation bound module=zoom method=rendered", "event=mute_observation_bound module=zoom method=rendered", false),
            ("end-of-meeting-asked", "event=end-of-meeting-asked", false),
        ]
        for item in cases {
            let line = MeetingLogLine(item.message, registered: ["zoom"])
            XCTAssertEqual(line?.text, item.text)
            XCTAssertEqual(line?.isFailure, item.isFailure, item.message)
        }
    }

    func testUnlistedMessagesStayLocal() {
        let messages = [
            "",
            "Meeting AVCapture input rebind: Private AirPods -> Private Mic (route)",
            "Failed to load meeting session \(self.session): errorCode=NSCocoaErrorDomain.260",
            "app-activated bundle=com.private.app",
            "browser-url-read outcome=found host=meet.google.com in-call=true bundle=com.google.Chrome",
            "Audio comparison probe armed at /Users/private/path",
            "Analytics upload outcome=failed queue=meeting_logs httpStatus=503",
            "Meeting with Private Name mode=inRoom",
        ]
        for message in messages { XCTAssertNil(MeetingLogLine(message), message) }
    }

    func testPrivateValuesNeverSurviveAnApprovedLine() throws {
        let messages = [
            "Meeting processing restarted session=\(self.session) reason=staleCheckpoint failure=changed(\"/Users/private/a.caf\")",
            "Meeting capture_event kind=/Users/private/a.caf track=https://private.example/x state=private@example.com",
            "Meeting save outcome=failed context=queued session=private-title title=private errorCode=private.vendor.7",
            "Meeting start outcome=failed mode=inRoom errorCode=private",
            "Meeting mute_observation bound module=private.module method=rendered",
            "Meeting summary outcome=failed kind=manual route=remote provider=Private-Bank model=/Users/private/model "
                + "session=\(self.session) errorCode=private.vendor.7 httpStatus=500 underlyingCode=private.vendor.8",
            "prompt-shown bundle=com.google.Chrome.app.privateapp",
            "episode-ended bundle=com.private.app",
        ]
        for message in messages {
            let line = try XCTUnwrap(MeetingLogLine(message, registered: ["zoom"]), message)
            XCTAssertFalse(line.text.lowercased().contains("private"), line.text)
            XCTAssertFalse(line.text.contains("/"), line.text)
        }
        XCTAssertEqual(
            MeetingLogLine(messages[2], registered: [])?.text,
            "event=save outcome=failed context=queued error_domain=other error_code=7"
        )
    }

    func testCallAppsAreReportedByModuleOrKind() {
        let zoom = MeetingCommunicationModuleHost.nativeModuleID(bundleIdentifier: "us.zoom.xos")
        XCTAssertNotNil(zoom)
        XCTAssertEqual(MeetingLogLine.callApp(bundleIdentifier: "us.zoom.xos"), zoom)
        XCTAssertEqual(MeetingLogLine.callApp(bundleIdentifier: "com.google.Chrome"), "browser")
        XCTAssertEqual(MeetingLogLine.callApp(bundleIdentifier: "com.google.Chrome.app.abc"), "browser")
        XCTAssertEqual(MeetingLogLine.callApp(bundleIdentifier: "com.example.notes"), "other")
        XCTAssertEqual(
            MeetingLogLine("confirm-rejected reason=deadline bundle=com.google.Chrome")?.text,
            "event=confirm-rejected reason=deadline call_app=browser"
        )
    }

    func testAppErrorsKeepTypeAndCaseFromTheRealDiagnosticCode() {
        let code = MeetingSessionFailure.diagnosticCode(for: MeetingCaptureError.applicationUnavailable("Private App"))
        XCTAssertEqual(
            MeetingLogLine("Meeting stop outcome=failed errorCode=\(code)")?.text,
            "event=stop outcome=failed error_domain=MeetingCaptureError error_code=applicationUnavailable"
        )
        XCTAssertEqual(AnalyticsErrorCode(diagnosticCode: "noSavedDirectory"), AnalyticsErrorCode(domain: "other", code: "noSavedDirectory"))
    }

    func testRealCrashLineIsAFailureWithTheCrashedVersion() {
        let report = AnalyticsCrashReport(
            identity: "hash",
            machExceptionType: 1,
            signalNumber: 11,
            objcExceptionNames: [],
            applicationVersion: "0.6.0-beta.1",
            applicationBuild: "90"
        )
        let line = MeetingLogLine(AnalyticsCrashReportSubscriber.logLine(report))
        XCTAssertEqual(
            line?.text,
            "event=crash_report_received exceptionType=EXC_BAD_ACCESS signal=SIGSEGV objcException=none "
                + "crashed_app_version=0.6.0-beta.1 crashed_build=90"
        )
        XCTAssertEqual(line?.isFailure, true)
    }
}
