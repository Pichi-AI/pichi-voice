@testable import FluidVoice_Debug
import XCTest

final class MeetingGenericCallReaderTests: XCTestCase {
    private let room = "https://call.example.invalid/abc#one"

    private nonisolated struct Tree: MeetingGenericCallReading {
        enum Error: Swift.Error { case stale }
        var edges = ["window": ["stage"], "stage": ["bar"], "bar": ["exit", "mic"]]
        var roles = ["window": "AXWindow", "exit": "AXButton", "mic": "AXButton"]
        var text = ["exit": ["Leave call"], "mic": ["Mute microphone"]]
        var document: String?
        var windows = ["window", "window"]
        var id: UInt32? = 32
        var valid = true
        var nextURL: String?
        var fail = false
        var frameURL: String?
        var replaceMic = false
        var disabled = Set<String>()
        func enabled(_ button: String) -> Bool { !disabled.contains(button) }
        var prohibitDocumentRead = false

        func role(_ element: String) -> String { roles[element] ?? "AXGroup" }
        func identifier(_ element: String) -> String? { nil }
        func children(_ element: String) throws -> [String] {
            if fail { throw Error.stale }
            return edges[element] ?? []
        }
        mutating func documentURL(_ element: String) -> String? {
            if prohibitDocumentRead { XCTFail("Web detection disabled") }
            if element == "iframe" { return frameURL }
            defer { if let nextURL { self.document = nextURL } }
            return document
        }
        mutating func activeWindow(pid: Int32, bundle: String) -> String? {
            guard pid == 12, bundle == "example.unknown", !windows.isEmpty else { return nil }
            return windows.removeFirst()
        }
        func windowID(_ window: String, pid: Int32, bundle: String) -> UInt32? { id }
        mutating func labels(_ button: String) -> [String] {
            defer { if button == "mic", replaceMic { text[button] = ["Test microphone"] } }
            return text[button] ?? []
        }
        func validate(_ path: [String]) -> Bool { valid }

        func read(browser: Bool = false, pid: Int32 = 12, bundle: String = "example.unknown") -> MeetingGenericCallMatch? {
            MeetingGenericCallScan(reader: self).match(processID: pid, bundleIdentifier: bundle, browser: browser)
        }
    }

    private func browser(_ url: String) -> Tree {
        var tree = Tree()
        tree.roles["stage"] = "AXWebArea"
        tree.document = url
        return tree
    }

    func testDisabledWebDetectionRejectsEmbeddedAndBrowserDocumentsBeforeReadingThem() {
        var tree = browser(room)
        tree.prohibitDocumentRead = true
        for browser in [true, false] {
            let match = MeetingGenericCallScan(reader: tree).match(
                processID: 12, bundleIdentifier: "example.unknown", browser: browser, allowWeb: false
            )
            XCTAssertNil(match)
        }
    }

    func testBoundToolbarWithExplicitExitAndSelfMicrophone() {
        var tree = Tree()
        XCTAssertEqual(tree.read(), .init(windowID: 32, documentID: nil, microphoneState: .unmuted))
        tree.roles["exit"] = "AXPopUpButton"
        tree.text["exit"] = ["Завершить звонок"]
        tree.text["mic"] = ["Включить микрофон (⌘ + M)"]
        XCTAssertEqual(tree.read()?.microphoneState, .muted)
        XCTAssertEqual(tree.read()?.windowID, 32)
        tree.text["mic"] = ["Turn off microphone"]
        tree.edges["bar"] = ["exit", "wrap"]
        tree.edges["wrap"] = ["mic"]
        XCTAssertEqual(tree.read()?.windowID, 32)
        tree.text["exit"] = ["Leave"]
        XCTAssertNil(tree.read(), "A generic exit control is not a call")
    }

    func testJitsiBeforeJoinAndWaitingForModeratorAlreadyHaveBothButtons() throws {
        var tree = browser("https://meet.jit.si/private-fixture")
        tree.text["exit"] = ["Leave the meeting"]
        tree.text["mic"] = ["Unmute microphone"]
        tree.roles["blocker"] = "AXButton"
        tree.edges["bar"] = ["exit", "mic", "blocker"]
        for label in ["Join meeting", "Join options", "Log-in", "Sign in", "Войти"] {
            tree.text["blocker"] = [label]
            XCTAssertNil(tree.read(browser: true), label)
        }
        tree.edges["bar"] = ["exit", "mic"]
        let muted = try XCTUnwrap(tree.read(browser: true))
        XCTAssertEqual(muted.microphoneState, .muted)
        tree.text["mic"] = ["Mute microphone"]
        let live = try XCTUnwrap(tree.read(browser: true))
        XCTAssertEqual(live.microphoneState, .unmuted)
        XCTAssertTrue(muted.sameCall(as: live))
        tree.text["mic"] = ["Mute", "Unmute"]
        XCTAssertNil(tree.read(browser: true))
    }

    func testJitsiToolbarToggleAndParticipantButtonFromUnknownHost() throws {
        var tree = browser("https://conference.example.invalid/room")
        tree.roles["roster"] = "AXCheckBox"
        tree.roles["mic"] = "AXCheckBox"
        tree.text["exit"] = ["Leave the meeting"]
        tree.text["mic"] = ["Unmute microphone"]
        tree.text["roster"] = ["Open participants panel. 1 participants"]
        tree.edges["bar"] = ["exit", "roster", "wrap"]
        tree.edges["wrap"] = ["mic"]
        let muted = try XCTUnwrap(tree.read(browser: true))
        XCTAssertEqual(muted.participantCount, 1)
        XCTAssertEqual(muted.microphoneState, .muted)
        tree.text["mic"] = ["Mute microphone"]
        tree.text["roster"] = ["Close participants panel. 2 participants"]
        let joined = try XCTUnwrap(tree.read(browser: true))
        XCTAssertTrue(muted.sameCall(as: joined))
        XCTAssertEqual(joined.participantCount, 2)
        XCTAssertEqual(joined.microphoneState, .unmuted)
        tree.text["roster"] = ["3 participants"]
        XCTAssertNil(tree.read(browser: true)?.participantCount)
        tree.text["roster"] = ["Open participants panel. 2 participants"]
        tree.edges["bar"] = ["exit", "wrap"]
        tree.edges["stage"] = ["bar", "roster"]
        XCTAssertNil(tree.read(browser: true)?.participantCount)
    }

    func testRemoteMuteAndPlainLeaveInTalkyCannotProveLocalMuteOrCall() {
        var tree = browser("https://talky.io/fixture")
        tree.text["exit"] = ["Leave"]
        tree.text["mic"] = ["Mute"]
        tree.edges["bar"] = ["exit", "anonymous"]
        tree.roles["anonymous"] = "AXButton"
        tree.edges["stage"] = ["bar", "peer"]
        tree.edges["peer"] = ["mic"]
        XCTAssertNil(tree.read(browser: true))
    }

    func testShortFinishRequiresCameraAndScreenSharingBesideLiveLocalMic() throws {
        var tree = browser("https://unregistered.example.invalid/room")
        tree.text["exit"] = ["Завершить"]
        tree.roles["mic"] = "AXCheckBox"
        tree.text["mic"] = ["Включить микрофон"]
        XCTAssertNil(tree.read(browser: true))
        tree.roles["camera"] = "AXCheckBox"
        tree.text["camera"] = ["Включить камеру"]
        tree.roles["share"] = "AXButton"
        tree.text["share"] = ["Показать экран в режиме Текст"]
        tree.edges["bar"] = ["exit", "wrap"]
        tree.edges["wrap"] = ["mic", "camera", "share"]
        XCTAssertEqual(try XCTUnwrap(tree.read(browser: true)).microphoneState, .muted)
        for name in ["exit", "mic", "camera", "share"] {
            tree.disabled = [name]
            XCTAssertNil(tree.read(browser: true), name)
        }
        tree.disabled = []
        tree.roles["join"] = "AXButton"
        tree.text["join"] = ["Создать встречу"]
        tree.edges["bar"] = ["exit", "wrap", "join"]
        XCTAssertNil(tree.read(browser: true))
        tree.edges["bar"] = ["exit", "wrap"]
        tree.edges["wrap"] = ["mic", "camera"]
        tree.edges["stage"] = ["bar", "share"]
        XCTAssertNil(tree.read(browser: true))
    }

    func testShallowNativeControlsNeedAnActualToolbar() {
        var tree = Tree()
        tree.edges["window"] = ["bar"]
        XCTAssertNil(tree.read())
        tree.roles["bar"] = "AXToolbar"
        XCTAssertEqual(tree.read()?.windowID, 32)
        tree.text["mic"] = ["Mute (someone else)"]
        XCTAssertNil(tree.read())
        tree.text["mic"] = ["Mute", "Leave call"]
        XCTAssertNil(tree.read())
    }

    func testSettingsPrejoinErrorsAndUnrelatedControlsFailClosed() {
        var tree = Tree()
        tree.edges["bar"] = ["mic"]
        XCTAssertNil(tree.read())
        tree.edges["bar"] = ["exit"]
        XCTAssertNil(tree.read())
        tree.edges["bar"] = ["exit", "mic", "other"]
        tree.roles["other"] = "AXButton"
        for label in ["Join now", "Test microphone", "Check speakers", "Присоединиться", "Проверить микрофон", "Rejoin", "Unmute", "End call"] {
            tree.text["other"] = [label]
            XCTAssertNil(tree.read(), label)
        }
        tree.text["other"] = ["Settings"]
        tree.text["mic"] = ["Mute participant"]
        XCTAssertNil(tree.read())
        tree.text["mic"] = ["Mute"]
        tree.roles["mic"] = "AXStaticText"
        XCTAssertNil(tree.read())
        tree.roles["mic"] = "AXButton"
        tree.roles["other"] = "AXSheet"
        XCTAssertNil(tree.read())
        tree.edges["bar"] = ["exit"]
        tree.edges["stage"] = ["bar", "participant"]
        tree.edges["participant"] = ["mic"]
        XCTAssertNil(tree.read(), "A participant-level mic cannot confirm a local call")
        tree.edges["bar"] = ["exit", "mic"]
        tree.roles["participant"] = "AXList"
        XCTAssertNotNil(tree.read(), "Rows and their participant controls must be skipped")
    }

    func testWindowFocusAndOwnershipMustSurviveTheRead() {
        XCTAssertNil(Tree().read(pid: 11))
        XCTAssertNil(Tree().read(bundle: "example.other"))
        XCTAssertNil(Tree(windows: []).read())
        XCTAssertNil(Tree(windows: ["window", "another"]).read())
        XCTAssertNil(Tree(id: nil).read())
        XCTAssertNil(Tree(id: 0).read())
        XCTAssertNil(Tree(valid: false).read())
        XCTAssertNil(Tree(replaceMic: true).read())
        XCTAssertNil(Tree(fail: true).read())
    }

    func testDocumentIsOpaqueAndCannotChangeOrFallBackToANativeWindow() {
        var tree = self.browser(room)
        XCTAssertEqual(tree.read(browser: true), .init(windowID: 32, documentID: room.hashValue, microphoneState: .unmuted))
        XCTAssertEqual(tree.read()?.documentID, room.hashValue)
        tree.nextURL = "https://call.example.invalid/abc#two"
        XCTAssertNil(tree.read(browser: true))
        tree.nextURL = nil
        tree.roles["iframe"] = "AXWebArea"
        tree.frameURL = "https://call.example.invalid/different"
        tree.edges["window"] = ["stage", "iframe"]
        XCTAssertNil(tree.read(browser: true))
        XCTAssertNil(tree.read())
        tree.edges["window"] = ["stage"]
        tree.edges["bar"] = ["exit", "iframe"]
        tree.edges["iframe"] = ["mic"]
        XCTAssertNil(tree.read(browser: true))
        tree.frameURL = room
        XCTAssertNil(tree.read(browser: true))
        XCTAssertNil(Tree().read(browser: true))
    }

    func testNoOverridesForKnownPlatformsAndSettingsPages() {
        for url in [
            "https://meet.google.com/abc-defg-hij", "https://app.zoom.us/settings",
            "https://teams.microsoft.com/room", "https://site.webex.com/room", "https://team.ktalk.ru/abc",
            "https://call.example.invalid/Settings/input", "https://call.example.invalid/prejoin",
            "https://call.example.invalid/app#/settings/audio", "file:///Users/preview", "about:blank", "https://@call.example.invalid/room"
        ] {
            XCTAssertNil(self.browser(url).read(browser: true), url)
        }
    }
}
