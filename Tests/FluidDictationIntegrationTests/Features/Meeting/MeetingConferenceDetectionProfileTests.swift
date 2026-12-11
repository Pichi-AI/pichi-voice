import PichiCallObservation
import XCTest
@testable import FluidVoice_Debug

final class MeetingConferenceDetectionProfileTests: XCTestCase {
    private let chrome = "com.google.Chrome"

    private func evidence(url: String, controls: [CommunicationControlSnapshot]) -> CommunicationModuleEvidence? {
        MeetingCommunicationModuleHost.snapshot.registry.resolve(snapshot: .init(
            bundleIdentifier: self.chrome, processID: 42, windowID: 7, documentURL: url, controls: controls
        ))
    }

    @MainActor
    func testLegacyCallURLWithoutCallControlsNamesItsModule() async {
        let legacy = StaticBrowserTabReader()
        let reader = MeetingModuleBrowserTabReader(legacy: legacy)
        legacy.result = BrowserTabURL(host: "meet.google.com", path: "/abc-defg-hij")
        let call = await reader.frontmostTabURL(bundleIdentifier: self.chrome, processID: -1)
        XCTAssertEqual(call?.communicationModuleID, "google-meet")
        XCTAssertNil(call?.communicationCallState)
        legacy.result = BrowserTabURL(host: "meet.google.com", path: "/abc-defg-hij", callState: .ended)
        let ended = await reader.frontmostTabURL(bundleIdentifier: self.chrome, processID: -1)
        XCTAssertNil(ended?.communicationModuleID, "A post-call page is not a call")
        legacy.result = BrowserTabURL(host: "meet.google.com", path: "/")
        let landing = await reader.frontmostTabURL(bundleIdentifier: self.chrome, processID: -1)
        XCTAssertNotNil(landing)
        XCTAssertNil(landing?.communicationModuleID, "A landing page is not a call")
    }

    func testKonturLeaveRoomAndWebexEndSessionExposeBothMicrophoneStates() {
        let surfaces = [
            ("https://team.ktalk.ru/room", "AXButton", ["Leave room", "Покинуть комнату"], "Выключить микрофон"),
            ("https://team.webex.com/room", "AXButton", ["End session", "Завершить совещание"], "Отключить микрофон"),
            ("https://team.webex.com/room", "AXPopUpButton", ["Покинуть совещание", "Leave meeting"], "Отключить микрофон")
        ]
        for (url, role, leaveLabels, unmutedLabel) in surfaces {
            for label in leaveLabels {
                let leave = CommunicationControlSnapshot(role: role, labels: [label])
                for (micLabel, state) in [("Включить микрофон", CommunicationMicrophoneState.muted), (unmutedLabel, .unmuted)] {
                    let value = self.evidence(url: url, controls: [leave, .init(role: "AXButton", labels: [micLabel])])
                    XCTAssertEqual(value?.callState, .inCall, label)
                    XCTAssertEqual(value?.microphoneState, state, micLabel)
                }
            }
        }
    }

    func testPopUpMenusAreNotGeneralPhaseOrMicrophoneSignals() {
        let leave = CommunicationControlSnapshot(role: "AXPopUpButton", labels: ["Leave call"])
        XCTAssertEqual(self.evidence(url: "https://meet.google.com/abc-defg-hij", controls: [leave])?.callState, .indeterminate)
        let webex = "https://team.webex.com/room"
        XCTAssertEqual(self.evidence(url: webex, controls: [.init(role: "AXPopUpButton", labels: ["Rejoin"])])?.callState, .indeterminate)
        XCTAssertEqual(self.evidence(url: webex, controls: [leave, .init(role: "AXPopUpButton", labels: ["Mute microphone"])])?.microphoneState,
                       .indeterminate)
    }

    func testRussianZoomCallTitleWithNoExplicitPhase() {
        let window = WindowSnapshot(processID: 42, windowID: 7, title: "Конференция Zoom", layer: 0)
        XCTAssertTrue(MeetingCommunicationModuleHost.matchesNativeWindow(window, bundleIdentifier: "us.zoom.xos"))
        let settings = WindowSnapshot(processID: 42, windowID: 8, title: "Настройки Zoom", layer: 0)
        XCTAssertFalse(MeetingCommunicationModuleHost.matchesNativeWindow(settings, bundleIdentifier: "us.zoom.xos"))
    }

    func testTeamsConsumerLegacyURLNeedsNumericIDInOneSegment() {
        let consumer = "teams.live.com"
        for path in ["/meet/9312345678901", "/v2/meet/9312345678901/"] {
            XCTAssertTrue(MeetingInCallURLMatcher.isInCallURL(host: consumer, path: path), path)
            XCTAssertFalse(MeetingInCallURLMatcher.isInCallURL(host: "teams.microsoft.com", path: path), path)
        }
        for path in ["/", "/start", "/v2/", "/meet/", "/v2/meet/settings", "/meet/123/transcript", "/meet/１２３"] {
            XCTAssertFalse(MeetingInCallURLMatcher.isInCallURL(host: consumer, path: path), path)
        }
    }

    func testTeamsConsumerHomeNeedsExplicitCallControlsOnTheSameSite() throws {
        let host = "teams.live.com"
        let path = "/v2/"
        let value = try XCTUnwrap(self.evidence(url: "https://" + host + path, controls: [
            .init(role: "AXButton", identifier: "hangup-button", labels: ["Leave"])
        ]))
        var tab = BrowserTabURL(host: host, path: path)
        XCTAssertFalse(tab.hasLiveMeetingEvidence(bundleIdentifier: self.chrome))
        tab.communicationModuleID = value.moduleID
        tab.communicationCallState = value.callState
        tab.callState = .inCall
        XCTAssertTrue(tab.hasLiveMeetingEvidence(bundleIdentifier: self.chrome))
        tab.host = "unrelated.example"
        XCTAssertFalse(tab.hasLiveMeetingEvidence(bundleIdentifier: self.chrome))
        tab.host = host
        tab.callState = .ended
        XCTAssertFalse(tab.hasLiveMeetingEvidence(bundleIdentifier: self.chrome))
    }
}

@MainActor
private final class StaticBrowserTabReader: BrowserTabReading {
    var result: BrowserTabURL?
    func frontmostTabURL(bundleIdentifier: String, processID: Int32) async -> BrowserTabURL? { self.result }
}
