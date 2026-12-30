import PichiCallObservation
import XCTest
@testable import FluidVoice_Debug

final class MeetingConferenceDetectionProfileTests: XCTestCase {
    private let chrome = "com.google.Chrome"

    func testMeetPreviewWithDeviceControlsIsNotAnActiveCall() {
        let url = "https://meet.google.com/abc-defg-hij"
        let mic = CommunicationControlSnapshot(role: "AXButton", labels: ["Turn off microphone"])
        let leave = CommunicationControlSnapshot(role: "AXButton", labels: ["Leave call"])
        for label in ["Join now", "Ask to join", "Присоединиться", "Запросить доступ"] {
            let join = CommunicationControlSnapshot(role: "AXButton", labels: [label])
            let preview = self.evidence(url: url, controls: [mic, join])
            XCTAssertEqual(preview?.callState, .prejoin)
            XCTAssertEqual(preview?.microphoneState, .indeterminate)
            XCTAssertEqual(self.evidence(url: url, controls: [mic, leave, join])?.callState, .indeterminate)
        }
        let connected = self.evidence(url: url, controls: [leave, mic])
        XCTAssertEqual(connected?.callState, .inCall)
        XCTAssertEqual(connected?.microphoneState, .unmuted)
    }

    func testWebexPermissionWarningOnlyIndicatesMuteInsideTheCall() {
        let url = "https://join-test.webex.com/wbxmjs/joinservice/"
        let warning = CommunicationControlSnapshot(
            role: "AXButton",
            labels: ["Microphone is currently muted - click to unmute Warning badge"]
        )
        let leave = CommunicationControlSnapshot(role: "AXPopUpButton", labels: ["Leave meeting"])
        let preview = self.evidence(url: url, controls: [warning])
        XCTAssertEqual(preview?.callState, .indeterminate)
        XCTAssertEqual(preview?.microphoneState, .indeterminate)
        let call = self.evidence(url: url, controls: [warning, leave])
        XCTAssertEqual(call?.callState, .inCall)
        XCTAssertEqual(call?.microphoneState, .muted)
        let conflicting = CommunicationControlSnapshot(role: "AXButton", labels: ["Mute my microphone"])
        XCTAssertEqual(self.evidence(url: url, controls: [warning, leave, conflicting])?.microphoneState, .indeterminate)
        let row = CommunicationControlSnapshot(role: "AXRow", labels: warning.labels)
        XCTAssertEqual(self.evidence(url: url, controls: [row, leave])?.microphoneState, .indeterminate)
    }

    func testKonturTransitionDoesNotAuthorizeTheMicrophone() {
        let url = "https://team.ktalk.ru/room"
        let join = CommunicationControlSnapshot(role: "AXButton", labels: ["Присоединиться"])
        let leave = CommunicationControlSnapshot(role: "AXButton", labels: ["Покинуть комнату"])
        let mic = CommunicationControlSnapshot(role: "AXButton", labels: ["Выключить микрофон"])
        XCTAssertEqual(self.evidence(url: url, controls: [join, mic])?.callState, .prejoin)
        let ambiguous = self.evidence(url: url, controls: [join, leave, mic])
        XCTAssertEqual(ambiguous?.callState, .indeterminate)
        XCTAssertEqual(ambiguous?.microphoneState, .indeterminate)
        XCTAssertEqual(self.evidence(url: url, controls: [leave, mic])?.microphoneState, .unmuted)
    }

    func testKonturLeaveMeetingRequiresOneExplicitMicrophoneAction() {
        let url = "https://team.ktalk.ru/sample-room"
        func button(_ labels: String...) -> CommunicationControlSnapshot {
            .init(role: "AXButton", labels: labels)
        }
        let leave = button("Leave meeting")
        let turnOn = button("Turn on microphone")
        let turnOff = button("Turn off microphone")
        let camera = button("Turn off camera")
        for (mic, state) in [(turnOn, CommunicationMicrophoneState.muted), (turnOff, .unmuted)] {
            let result = self.evidence(url: url, controls: [leave, camera, mic])
            XCTAssertEqual(result?.callState, .inCall)
            XCTAssertEqual(result?.microphoneState, state)
        }
        for controls in [
            [leave, camera], [leave, button("Microphone")], [leave, button("Turn off microphone for participant")],
            [turnOff], [leave, turnOff, turnOff], [leave, turnOn, turnOff], [leave, leave, turnOff],
            [leave, button("Turn on microphone", "Turn off microphone")], [button("Leave meeting", "Turn off microphone")],
            [leave, turnOff, button("Join meeting")], [leave, turnOff, button("Rejoin")]
        ] {
            let result = self.evidence(url: url, controls: controls)
            XCTAssertEqual(result?.callState, .indeterminate)
            XCTAssertEqual(result?.microphoneState, .indeterminate)
        }
    }

    func testHostPreviewAndEquipmentCannotBecomeMTSCallsWhenJoinIsMissing() {
        let ownerEnd = CommunicationControlSnapshot(role: "AXButton", labels: ["Завершить встречу"])
        let mic = CommunicationControlSnapshot(role: "AXButton", labels: ["Включить микрофон"])
        let leave = CommunicationControlSnapshot(role: "AXButton", labels: ["Покинуть встречу"])
        let room = "https://my.mts-link.ru/test-room"
        XCTAssertNotEqual(self.evidence(url: room, controls: [ownerEnd])?.callState, .inCall)
        XCTAssertEqual(self.evidence(url: room, controls: [ownerEnd, mic])?.callState, .inCall)
        for label in ["Check sound", "Check speakers", "Проверить звук", "Подключиться"] {
            let test = CommunicationControlSnapshot(role: "AXButton", labels: [label])
            let result = self.evidence(url: room, controls: [test, mic, leave])
            XCTAssertNotEqual(result?.callState, .inCall)
            XCTAssertEqual(result?.microphoneState, .indeterminate)
        }
        XCTAssertNotEqual(self.evidence(url: room, controls: [ownerEnd, leave, mic])?.callState, .inCall)
    }

    func testRussianWebClientsNeedDistinctUniqueExitAndLocalMic() {
        let mic = CommunicationControlSnapshot(role: "AXButton", labels: ["Включить микрофон"])
        let reverse = CommunicationControlSnapshot(role: "AXButton", labels: ["Выключить микрофон"])
        for (url, label) in [("https://team.ktalk.ru/fixture", "Покинуть комнату"),
                             ("https://events.webinar.ru/fixture", "Выйти из встречи")] {
            let leave = CommunicationControlSnapshot(role: "AXButton", labels: [label])
            let merged = CommunicationControlSnapshot(role: "AXButton", labels: [label, "Включить микрофон"])
            for controls in [[leave], [merged], [mic, mic, leave], [leave, mic, reverse], [leave, leave, mic]] {
                let result = self.evidence(url: url, controls: controls)
                XCTAssertNotEqual(result?.callState, .inCall, url)
                XCTAssertEqual(result?.microphoneState, .indeterminate, url)
            }
            XCTAssertEqual(self.evidence(url: url, controls: [leave, mic])?.microphoneState, .muted)
            XCTAssertEqual(self.evidence(url: url, controls: [leave, reverse])?.microphoneState, .unmuted)
        }
    }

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

    func testNativeTeamsCallIsKnownByItsHangUpButtonInBothRolesAndAnyLanguage() {
        for role in ["AXButton", "AXPopUpButton"] {
            for label in ["Выйти", "Leave", "Verlassen"] {
                let leave = CommunicationControlSnapshot(role: role, identifier: "hangup-button", labels: [label])
                XCTAssertEqual(self.teams([leave])?.callState, .inCall, "\(role) \(label)")
                let mic = CommunicationControlSnapshot(role: "AXButton", labels: ["Включить микрофон"])
                XCTAssertEqual(self.teams([leave, mic])?.microphoneState, .muted, role)
            }
        }
    }

    func testNativeTeamsJoinScreenAndChatsAreNotACall() {
        func button(_ label: String, id: String? = nil) -> CommunicationControlSnapshot {
            .init(role: "AXButton", identifier: id, labels: [label])
        }
        let surfaces: [(String, [CommunicationControlSnapshot])] = [
            ("join screen", [button("Присоединиться сейчас", id: "prejoin-join-button"), button("Включить микрофон")]),
            ("sign out", [button("Выйти")]),
            ("chat", [button("Leave"), button("Покинуть"), button("Ответить"), button("Выйти", id: "leave-chat")]),
            ("resume", [button("Возобновить"), button("Resume call")]),
            ("incoming call", [button("Accept call"), button("Ответить")]),
        ]
        for (name, controls) in surfaces {
            let evidence = self.teams(controls)
            XCTAssertEqual(evidence?.callState, .indeterminate, name)
            XCTAssertEqual(evidence?.microphoneState, .indeterminate, name)
        }
    }

    func testOtherButtonsOfANativeTeamsCallDoNotChangeItsPhase() {
        let leave = CommunicationControlSnapshot(role: "AXButton", identifier: "hangup-button", labels: ["Выйти"])
        let mic = CommunicationControlSnapshot(role: "AXButton", labels: ["Выключить микрофон"])
        for label in ["Ответить", "Accept call", "Возобновить", "Resume"] {
            let evidence = self.teams([leave, mic, .init(role: "AXButton", labels: [label])])
            XCTAssertEqual(evidence?.callState, .inCall, label)
            XCTAssertEqual(evidence?.microphoneState, .unmuted, label)
        }
    }

    func testTeamsOnTheWebKeepsItsOwnRules() {
        let work = "https://teams.microsoft.com/v2/", home = "https://teams.live.com/v2/"
        let popUp = CommunicationControlSnapshot(role: "AXPopUpButton", identifier: "hangup-button", labels: ["Выйти"])
        let unnamed = CommunicationControlSnapshot(role: "AXButton", identifier: "hangup-button", labels: ["Verlassen"])
        for url in [work, home] {
            for control in [popUp, unnamed] { XCTAssertEqual(self.evidence(url: url, controls: [control])?.callState, .indeterminate, url) }
        }
        XCTAssertEqual(self.evidence(url: work, controls: [.init(role: "AXButton", labels: ["Leave"])])?.callState, .inCall)
        XCTAssertEqual(self.evidence(url: work, controls: [.init(role: "AXButton", labels: ["Ответить"])])?.callState, .ringing)
        XCTAssertEqual(self.evidence(url: work, controls: [.init(role: "AXButton", labels: ["Возобновить"])])?.callState, .onHold)
        XCTAssertEqual(self.evidence(url: home, controls: [.init(role: "AXButton", labels: ["Leave"])])?.callState, .indeterminate)
    }

    func testTheRulesForVideoDoNotChangeTheTeamsApp() throws {
        let modules = MeetingCommunicationModuleHost.snapshot
        let rules = [modules, modules.forCallVideo]
        for (control, state) in [
            (CommunicationControlSnapshot(role: "AXPopUpButton", identifier: "hangup-button", labels: ["Verlassen"]), CommunicationCallState.inCall),
            (.init(role: "AXButton", labels: ["Rejoin"]), .ended),
            (.init(role: "AXButton", labels: ["Leave"]), .indeterminate),
        ] {
            for rules in rules {
                let selectors = try XCTUnwrap(rules.registration(id: "microsoft-teams")).module.descriptor.selectors
                if state != .indeterminate { XCTAssertTrue(selectors.contains { $0.matches(control) }, "The reader looks for it") }
                let snapshot = CommunicationObservationSnapshot(
                    bundleIdentifier: "com.microsoft.teams2",
                    processID: 42,
                    windowID: 7,
                    controls: [control]
                )
                XCTAssertEqual(rules.resolve(snapshot)?.callState, state)
            }
        }
        XCTAssertEqual(rules[0].registry.modules.map(\.descriptor.id), rules[1].registry.modules.map(\.descriptor.id))
    }

    func testTeamsAtItsCloudHostNeedsTheButtonsOfACall() {
        let leave = CommunicationControlSnapshot(role: "AXButton", identifier: "hangup-button", labels: ["Leave"])
        let modules = MeetingCommunicationModuleHost.snapshot
        for (host, isTeams) in [
            ("teams.cloud.microsoft", true), ("teams.cloud.microsoft.example.com", false), ("evil-teams.cloud.microsoft", false),
            ("a.teams.cloud.microsoft", false), ("outlook.cloud.microsoft", false), ("cloud.microsoft", false),
        ] {
            let url = "https://\(host)/v2/"
            XCTAssertEqual(self.evidence(url: url, controls: [leave])?.callState, isTeams ? .inCall : nil, host)
            XCTAssertNotEqual(self.evidence(url: url, controls: [])?.callState, .inCall, host)
            let page = CommunicationObservationSnapshot(
                bundleIdentifier: self.chrome,
                processID: 42,
                windowID: 7,
                documentURL: url,
                controls: [leave]
            )
            XCTAssertEqual(modules.forCallVideo.resolve(page)?.callState, isTeams ? .inCall : nil, host)
            for path in ["/", "/v2/", "/l/meetup-join/abc"] { XCTAssertFalse(MeetingInCallURLMatcher.isInCallURL(host: host, path: path), host + path) }
        }
        XCTAssertTrue(MeetingInCallURLMatcher.isInCallURL(host: "teams.microsoft.com", path: "/l/meetup-join/abc"))
    }

    private func teams(_ controls: [CommunicationControlSnapshot]) -> CommunicationModuleEvidence? {
        MeetingCommunicationModuleHost.snapshot.resolve(.init(
            bundleIdentifier: "com.microsoft.teams2",
            processID: 42,
            windowID: 7,
            controls: controls
        ))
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
