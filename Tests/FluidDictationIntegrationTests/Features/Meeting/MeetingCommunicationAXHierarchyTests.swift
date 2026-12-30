import XCTest
import PichiCallObservation
@testable import FluidVoice_Debug

final class MeetingCommunicationAXHierarchyTests: XCTestCase {
    func testFocusRecoveryNeverSelectsAnUnfocusedWindowOrAnotherProcess() {
        func recover(_ child: Int?, _ main: Int?, focused: Bool = false, front: Bool = true) -> Int? {
            MeetingWindowFocus.fallback(
                foreground: front, controlWindow: child, mainWindow: main, mainHasFocus: focused,
                owns: { [7, 8].contains($0) }
            )
        }
        XCTAssertEqual(recover(7, nil), 7)
        XCTAssertEqual(recover(7, 7), 7)
        XCTAssertEqual(recover(nil, 7, focused: true), 7)
        XCTAssertNil(recover(nil, 7))
        XCTAssertNil(recover(nil, nil))
        XCTAssertNil(recover(7, 8, focused: true))
        XCTAssertNil(recover(9, nil))
        XCTAssertNil(recover(nil, 9, focused: true))
        XCTAssertNil(recover(7, 7, front: false))
    }

    private typealias Hierarchy = MeetingCommunicationAXHierarchy<String>
    private let room = "https://telemost.yandex.ru/j/fixture"

    private struct Tree: MeetingCommunicationAXHierarchyReading {
        var links: [String: [String]]
        var urls: [String: String]
        var containersRead: [String] = []

        func role(_ node: String) -> String {
            if node.hasPrefix("frame") { return "AXWebArea" }
            if node.hasPrefix("button") { return "AXButton" }
            return node == "window" ? "AXWindow" : "AXGroup"
        }
        func documentURL(_ node: String) -> String? { self.urls[node] }
        mutating func children(_ node: String) -> [String] {
            self.containersRead.append(node)
            return self.links[node] ?? []
        }
        func identifier(_ node: String) -> String? { node }
    }

    private func surface(_ tree: inout Tree, depth: Int = 16) throws -> Hierarchy.Surface? {
        guard let path = try Hierarchy.outerDocument(in: "window", reader: &tree),
              let top = path.last, let url = tree.documentURL(top) else { return nil }
        return try Hierarchy.surface(prefix: path, browserURL: url, browserDepth: depth, reader: &tree) { control, _ in
            control.path.last != "buttonOther"
        }
    }

    func testWindowedTelemostOwnsOnlyTheControlsInItsExactCallFrame() throws {
        let top = "https://telemost.yandex.ru/j/12345678901234?fixture=1"
        let child = "https://telemost.yandex.ru/private-join/12345678901234?test=2"
        let registration = try XCTUnwrap(TelemostCommunicationModule.registration)
        let rule = try XCTUnwrap(registration.ownsEmbeddedCall)
        XCTAssertTrue(rule(top, child))
        for other in [
            "https://telemost.yandex.ru/private-join/12345678901235",
            "https://telemost.yandex.com/private-join/12345678901234",
            "https://telemost.yandex.ru.attacker.invalid/private-join/12345678901234",
            "https://user@telemost.yandex.ru/private-join/12345678901234",
            "https://telemost.yandex.ru:8123/private-join/12345678901234",
            "https://telemost.yandex.ru/private-join/12345678901234/other",
            "http://telemost.yandex.ru/private-join/12345678901234"
        ] {
            XCTAssertFalse(rule(top, other))
        }
        XCTAssertFalse(rule("https://telemost.yandex.ru/j/fixture", "https://telemost.yandex.ru/private-join/fixture"))
        var tree = Tree(
            links: ["frameHome": ["buttonSidebar", "stage"], "stage": ["frameVideo"],
                    "frameVideo": ["toolbar"], "toolbar": ["buttonLocal", "buttonLeave"]],
            urls: ["frameHome": top, "frameVideo": child]
        )
        func inspect() throws -> Hierarchy.Surface? {
            try Hierarchy.surface(
                prefix: ["frameHome"],
                browserURL: top,
                ownsEmbeddedCall: rule,
                reader: &tree
            ) { _, _ in true }
        }
        let call = try XCTUnwrap(inspect())
        XCTAssertEqual(call.frames, ["frameHome", "frameVideo"])
        XCTAssertEqual(Set(call.controls.compactMap { $0.path.last }), ["buttonLocal", "buttonLeave"])
        XCTAssertTrue(try call.stillOwnsFrames(reader: &tree))
        let pinned = call.keeping(call.controls)
        tree.urls["frameVideo"] = child + "&changed=1"
        XCTAssertFalse(try pinned.stillOwnsFrames(reader: &tree))
        XCTAssertNotEqual(try inspect()?.documentVersion, call.documentVersion)
        tree.urls["frameVideo"] = child
        tree.links["stage"] = ["frameVideo", "frameDuplicate"]
        tree.urls["frameDuplicate"] = child
        XCTAssertNil(try inspect())
    }

    func testEmbeddedTelemostNeverJoinsAcrossFramesAndMustStillOwnItsParent() throws {
        let parent = "https://telemost.yandex.com/j/1234567890"
        let inner = "https://telemost.yandex.com/private-join/1234567890"
        let rule = try XCTUnwrap(TelemostCommunicationModule.registration?.ownsEmbeddedCall)
        var tree = Tree(
            links: ["frameOuter": ["buttonLeave", "frameChild"], "frameChild": ["buttonLocal"]],
            urls: ["frameOuter": parent, "frameChild": inner]
        )
        let surface = try XCTUnwrap(Hierarchy.surface(
            prefix: ["frameOuter"],
            browserURL: parent,
            ownsEmbeddedCall: rule,
            reader: &tree
        ) { _, _ in true })
        XCTAssertEqual(surface.controls.compactMap { $0.path.last }, ["buttonLocal"])
        tree.urls["frameOuter"] = parent + "?other"
        XCTAssertFalse(try surface.stillOwnsFrames(reader: &tree))
    }

    func testFocusedWindowUsedOnlyForEmptyInventoryAndSelectedBrowser() {
        XCTAssertEqual(MeetingCommunicationAXProbe.observationWindows(["one", "two"], allowFocused: true) {
            XCTFail("The complete inventory has priority"); return "two"
        }, ["one", "two"])
        XCTAssertEqual(MeetingCommunicationAXProbe.observationWindows([], allowFocused: false) { "foreign" }, [])
        XCTAssertEqual(MeetingCommunicationAXProbe.observationWindows([], allowFocused: true) { "call" }, ["call"])
        XCTAssertEqual(MeetingCommunicationAXProbe.observationWindows([], allowFocused: true) { nil as String? }, [])
    }

    func testOnlyFocusedWindowCanConfirmWhenTwoWindowsOpenTheSameMeetLink() {
        func selected(_ ids: [Int], focused: Int?) -> [Int] {
            MeetingCommunicationAXProbe.observationWindows(ids, allowFocused: true, requireFocused: true) { focused }
        }
        XCTAssertEqual(selected([1, 2], focused: 2), [2])
        XCTAssertEqual(selected([1, 2], focused: 3), [])
        XCTAssertEqual(selected([1, 2], focused: nil), [])
        XCTAssertEqual(selected([], focused: 2), [2])
    }

    func testMeetToolbarAtObservedBrowserDepth() throws {
        var tree = Tree(links: ["window": ["frameCall"], "frameCall": ["buttonLeave", "group1"]],
                        urls: ["frameCall": "https://meet.google.com/abc-defg-hij"])
        for i in 1..<17 { tree.links["group" + String(i)] = ["group" + String(i + 1)] }
        tree.links["group12", default: []].append("buttonMic")
        tree.links["group17"] = ["buttonTooDeep"]
        let surface = try XCTUnwrap(self.surface(&tree))
        XCTAssertEqual(Set(surface.controls.compactMap(\.path.last)), ["buttonLeave", "buttonMic"])
    }

    func testBrowserWithManyHiddenWindowsStillGivesItsWindows() throws {
        let application = MeetingApplicationIdentity(bundleIdentifier: "com.google.Chrome", processID: 42, displayName: "Chrome")
        func record(_ id: Int, owner: Int = 42, layer: Int = 0) -> [String: Any] {
            [
                kCGWindowNumber as String: id,
                kCGWindowOwnerPID as String: owner,
                kCGWindowLayer as String: layer,
                kCGWindowBounds as String: ["X": id, "Y": 0, "Width": 800, "Height": 600],
            ]
        }
        let records = (1...40).map { record($0) } + [record(41, owner: 7), record(43, layer: 3)]
        let all = try XCTUnwrap(MeetingCommunicationAXProbe.windowDescriptors(records, application: application, processID: 42, boundWindowID: nil))
        XCTAssertEqual(all.map(\.windowID), Array(1...40))
        let bound = MeetingCommunicationAXProbe.windowDescriptors(records, application: application, processID: 42, boundWindowID: 5)
        XCTAssertEqual(bound?.map(\.windowID), [5])
        let excessive = (1...513).map { record($0) }
        XCTAssertNil(MeetingCommunicationAXProbe.windowDescriptors(excessive, application: application, processID: 42, boundWindowID: nil))
    }

    func testTelemostLeaveButtonIsReachedOnlyWithItsOwnDepth() throws {
        var tree = Tree(links: ["window": ["frameCall"], "frameCall": ["group1"]], urls: ["frameCall": self.room])
        for i in 1..<21 { tree.links["group" + String(i)] = ["group" + String(i + 1)] }
        tree.links["group17", default: []].append("buttonLeave")
        tree.links["group18", default: []].append("buttonMic")
        tree.links["group20", default: []].append("buttonTooDeep")
        let depth = try XCTUnwrap(MeetingCommunicationModuleHost.snapshot.registration(id: "yandex-telemost")).browserControlDepth
        let found = try XCTUnwrap(self.surface(&tree, depth: depth))
        XCTAssertEqual(Set(found.controls.compactMap(\.path.last)), ["buttonLeave", "buttonMic"])
        XCTAssertEqual(try XCTUnwrap(self.surface(&tree)).controls.count, 0)
        XCTAssertEqual(MeetingCommunicationModuleHost.snapshot.registration(id: "google-meet")?.browserControlDepth, 16)
    }

    func testOnlyTeamsLooksDeeperInItsOwnWindows() throws {
        var tree = Tree(links: ["window": ["group1"]], urls: [:])
        for i in 1..<17 { tree.links["group" + String(i)] = ["group" + String(i + 1)] }
        tree.links["group11", default: []].append("buttonShallow")
        tree.links["group12", default: []].append("buttonDeep")
        tree.links["group15", default: []].append("buttonLeave")
        tree.links["group16", default: []].append("buttonTooDeep")
        for registration in MeetingCommunicationModuleHost.snapshot.registrations {
            let surface = try XCTUnwrap(Hierarchy.surface(
                prefix: ["window"],
                browserURL: nil,
                nativeDepth: registration.nativeControlDepth,
                reader: &tree
            ) { _, _ in true })
            let isTeams = registration.module.descriptor.id == "microsoft-teams"
            XCTAssertEqual(
                Set(surface.controls.compactMap(\.path.last)),
                isTeams ? ["buttonShallow", "buttonDeep", "buttonLeave"] : ["buttonShallow"],
                registration.module.descriptor.id
            )
            XCTAssertEqual(registration.readsNativeDOMIdentifiers, isTeams, registration.module.descriptor.id)
        }
    }

    func testTheProgramDecidesHowItsOwnWindowsAreRead() {
        let expected = [
            ("com.microsoft.teams2", 16, true),
            ("us.zoom.xos", 12, false),
            ("Cisco-Systems.Spark", 12, false),
            ("com.tinyspeck.slackmacgap", 12, false),
            ("ru.keepcoder.Telegram", 12, false),
            ("com.google.Chrome", 12, false),
        ]
        for (bundle, depth, readsDOM) in expected {
            let reading = MeetingCommunicationAXProbe.nativeReading(bundleIdentifier: bundle, modules: MeetingCommunicationModuleHost.snapshot)
            XCTAssertEqual(reading.depth, depth, bundle)
            XCTAssertEqual(reading.readsDOMIdentifiers, readsDOM, bundle)
        }
    }

    func testOnlyTheVideoOfTeamsReadsIdentifiersOfAPage() {
        for (document, isRead) in [
            ("https://teams.microsoft.com/v2/", true), ("https://teams.live.com/v2/", true),
            ("https://teams.cloud.microsoft/", true),
            ("https://meet.google.com/abc-defg-hij", false), ("https://example.com/", false),
        ] {
            XCTAssertEqual(
                MeetingCommunicationAXProbe.readsPageIdentifiers(
                    bundleIdentifier: "com.google.Chrome",
                    document: document,
                    modules: MeetingCommunicationModuleHost.snapshot
                ),
                isRead,
                document
            )
        }
    }

    func testButtonsBelongToAWindowOnlyWhenItsFrameOrTitleTellsItFromTheOthers() {
        let area = CGRect(x: 0, y: 30, width: 1920, height: 1050), side = area.offsetBy(dx: 400, dy: 0)
        func listed(_ id: UInt32, _ frame: CGRect, _ title: String?) -> MeetingMuteControlLocator.WindowDescriptor {
            .init(windowID: id, processID: 42, bundleIdentifier: "com.microsoft.teams2", frame: frame, title: title)
        }
        func match(
            _ id: UInt32,
            _ shown: [(CGRect, String?)],
            _ descriptors: [MeetingMuteControlLocator.WindowDescriptor]
        ) -> MeetingCommunicationAXProbe.WindowMatch {
            MeetingCommunicationAXProbe.match(id, among: shown.map { (frame: $0.0, title: $0.1) }, descriptors: descriptors)
        }
        let chats = listed(1, area, "Chats"), call = listed(2, area, "Call")
        let both: [(CGRect, String?)] = [(area, "Call"), (area, "Chats")]
        XCTAssertEqual(match(1, both, [chats, call]), .found(1))
        XCTAssertEqual(match(2, both, [chats, call]), .found(0))
        XCTAssertEqual(match(1, [(area, "Call")], [chats, call]), .unclear, "The chats are not listed, the call covers their place")
        XCTAssertEqual(match(1, both, [chats, listed(2, side, "Call")]), .unclear, "The call moved after the list was read")
        for title in [nil, "", "Teams"] {
            XCTAssertEqual(match(1, [(area, title), (area, title)], [listed(1, area, title), listed(2, area, title)]), .unclear)
        }
        XCTAssertEqual(match(1, [(area, nil), (side, nil)], [listed(1, area, nil), listed(2, side, nil)]), .found(0))
        XCTAssertEqual(match(1, [(side, "Call")], [chats, listed(2, side, "Call")]), .unclear)
        XCTAssertEqual(match(1, [(area, "Call")], [chats, listed(2, side, "Call")]), .unclear, "Only the moved call is shown")
        XCTAssertEqual(match(1, [(area, "Chats, renamed")], [chats, listed(2, side, "Call")]), .found(0))
        XCTAssertEqual(match(3, both, [chats, call]), .absent)
        XCTAssertEqual(
            MeetingMuteControlLocator.matchingWindow(processID: 42, frame: area, title: "Call", windows: [chats])?.windowID,
            1,
            "One listed window is matched by its frame alone"
        )
        XCTAssertTrue(MeetingCommunicationAXProbe.callWindow.comparesAllWindows)
        XCTAssertFalse(MeetingCommunicationAXProbe.shared.comparesAllWindows)
    }

    func testSeveralPagesOfCallServicesNeedAnAnswerEach() {
        for (windows, results, isWhole) in [(0, 0, true), (1, 0, true), (1, 1, true), (2, 2, true), (2, 1, false), (3, 0, false)] {
            XCTAssertEqual(MeetingCommunicationAXProbe.answersForAll(windows, results: results), isWhole, "\(windows) \(results)")
        }
    }

    func testPageIdentifiersAreReadOnlyOnRequestAndFallBackToTheNativeOne() {
        func identifier(_ attributes: [String: String], readsDOM: Bool) -> String? {
            MeetingCommunicationAXProbe.identifier(readsDOMIdentifiers: readsDOM) { attributes[$0] }
        }
        let both = ["AXDOMIdentifier": "hangup-button", "AXIdentifier": "native"]
        XCTAssertEqual(identifier(both, readsDOM: true), "hangup-button")
        XCTAssertEqual(identifier(both, readsDOM: false), "native")
        XCTAssertNil(identifier(["AXDOMIdentifier": "hangup-button"], readsDOM: false))
        XCTAssertEqual(identifier(["AXDOMIdentifier": "", "AXIdentifier": "native"], readsDOM: true), "native")
        XCTAssertNil(identifier([:], readsDOM: true))
    }

    func testMicrophoneInTheCallToolbarWinsOverOtherPeoplesButtons() throws {
        var tree = Tree(links: [
            "window": ["frameCall"],
            "frameCall": ["buttonSidebarMic", "stage"],
            "stage": ["toolbar", "panel"],
            "toolbar": ["buttonLeave", "tools"],
            "tools": ["buttonMic"],
            "panel": ["buttonPeerMic"],
        ], urls: ["frameCall": self.room])
        let controls = try XCTUnwrap(self.surface(&tree)).controls
        let leave = try XCTUnwrap(controls.first { $0.path.last == "buttonLeave" })
        let others = controls.filter { $0.path.last != "buttonLeave" }
        XCTAssertEqual(others.count, 3)
        XCTAssertEqual(Hierarchy.closest(to: leave, among: others).compactMap(\.path.last), ["buttonMic"])
        XCTAssertTrue(Hierarchy.closest(to: leave, among: []).isEmpty)
        let peer = Hierarchy.Control(path: ["window", "frameCall", "stage", "panel", "buttonPeerMic"], ancestors: [])
        XCTAssertTrue(Hierarchy.closest(to: leave, among: [peer]).isEmpty)
        let duplicate = Hierarchy.Control(path: ["window", "frameCall", "stage", "toolbar", "buttonSecond"], ancestors: [])
        XCTAssertEqual(Hierarchy.closest(to: leave, among: others + [duplicate]).count, 2)
        XCTAssertTrue(Hierarchy.localMicrophone(near: [leave], among: others + [duplicate]).isEmpty)
        XCTAssertTrue(Hierarchy.localMicrophone(near: [leave, leave], among: others).isEmpty)
        XCTAssertEqual(Hierarchy.localMicrophone(near: [leave], among: others).first?.path.last, "buttonMic")
        let telemost = MeetingCommunicationModuleHost.snapshot.registration(id: "yandex-telemost")
        XCTAssertEqual(telemost?.readsControlsNearLeaveButton, true)
        XCTAssertEqual(MeetingCommunicationModuleHost.snapshot.registration(id: "google-meet")?.readsControlsNearLeaveButton, false)
        for id in ["kontur-talk", "mts-link"] {
            XCTAssertEqual(MeetingCommunicationModuleHost.snapshot.registration(id: id)?.readsControlsNearLeaveButton, true)
            let peers = others.filter { $0.path.last != "buttonMic" }
            XCTAssertTrue(Hierarchy.localMicrophone(near: [leave], among: peers).isEmpty)
        }
    }

    func testTelemostKeepsOnlyLocalToolbarMuteWithParticipantsAndSidebarOpen() throws {
        let modules = MeetingCommunicationModuleHost.snapshot
        let profile = try XCTUnwrap(modules.registration(id: "yandex-telemost")?.toolbar)
        func control(_ parts: String...) -> Hierarchy.Control {
            .init(path: ["window", "frameCall", "stage"] + parts, ancestors: [])
        }
        let leave = control("toolbar_abc", "right", "endCallButtonWrapper_def", "leave")
        let mic = control("toolbar_abc", "left", "MicrophoneButton_abc", "container", "mic")
        let tile = control("grid", "participantName", "tile")
        let sidebar = control("sidebar", "Participant", "mute")
        let other = control("toolbar_other", "left", "MicrophoneButton_abc", "otherMic")
        let duplicate = control("toolbar_abc", "left", "MicrophoneButton_def", "otherMic")
        func select(_ controls: [Hierarchy.Control]) -> [Hierarchy.Control] {
            Hierarchy.localMicrophone(near: [leave], among: controls, toolbar: profile) { [$0] }
        }
        XCTAssertTrue(select([tile, sidebar, other]).isEmpty)
        XCTAssertTrue(select([mic, duplicate]).isEmpty)
        XCTAssertTrue(select([control("toolbar_abc", "MicrophoneButtonOutside", "mic")]).isEmpty)
        let selected = select([sidebar, tile, mic, other])
        XCTAssertEqual(selected.map(\.path), [mic.path])
        func state(_ action: String, preview: Bool = false) -> CommunicationModuleEvidence? {
            var controls = [CommunicationControlSnapshot(role: "AXButton", labels: ["Выйти из встречи"])]
            controls += selected.map { _ in CommunicationControlSnapshot(role: "AXButton", labels: [action]) }
            if preview { controls.append(.init(role: "AXButton", labels: ["Подключиться"])) }
            return modules.resolve(.init(
                bundleIdentifier: "com.google.Chrome", processID: 33, windowID: 4, documentURL: room, controls: controls
            ))
        }
        XCTAssertEqual(state("Включить микрофон")?.microphoneState, .muted)
        XCTAssertEqual(state("Выключить микрофон")?.microphoneState, .unmuted)
        XCTAssertNotEqual(state("Включить микрофон", preview: true)?.callState, .inCall)
    }

    func testToolbarsOfLiveKonturAndMTSCallsGiveTheirOwnMicrophone() throws {
        let modules = MeetingCommunicationModuleHost.snapshot
        func select(_ id: String, leave: [String], microphones: [[String]]) throws -> [[String]] {
            let toolbar = try XCTUnwrap(modules.registration(id: id)?.toolbar)
            func control(_ path: [String]) -> Hierarchy.Control { .init(path: ["window", "frameCall"] + path, ancestors: []) }
            return Hierarchy.localMicrophone(near: [control(leave)], among: microphones.map(control), toolbar: toolbar) {
                $0.split(separator: " ").map(String.init)
            }.map { Array($0.path.dropFirst(2)) }
        }
        let bar = ["bottom", "steps _outer", "wrapper", "content", "group"]
        let konturLeave = bar + ["button", "wrapper _negative", "main-button", "buttonLeave"]
        let konturMic = bar + ["button", "inner", "wrapper _with-toggler _grayed", "main-button", "buttonMic"]
        let konturTile = ["participants", "grid-participant", "wrapper", "info-container", "buttonTileMic"]
        XCTAssertEqual(try select("kontur-talk", leave: konturLeave, microphones: [konturTile, konturMic]), [konturMic])
        XCTAssertEqual(try select("kontur-talk", leave: konturLeave, microphones: [konturTile]), [])

        let mts = ["webinar-app", "NewStreamToolBar__root___br8En"]
        let end = mts + ["MeetingOnboardingHint__root___o5b6m", "MeetingOnboardingHint__wrapper___G7Uyz", "UiKitIconButton__container___mm3e4", "buttonEnd"]
        let mtsMic = mts + ["group", "UiKitSplitButton__root___x5TCD UiKitSplitButton__activeColor", "buttonMic"]
        let mtsTile = ["webinar-app", "stream-vcs-wrapper", "VcsItem__vcsItem___EzoIY", "VcsItemControls__buttonContainer___jH7kB", "buttonTileMic"]
        let preview = ["webinar-app", "modal PrepareVCSModal__root___ifWi3", "buttonPreviewMic"]
        XCTAssertEqual(try select("mts-link", leave: end, microphones: [mtsTile, mtsMic]), [mtsMic])
        XCTAssertEqual(try select("mts-link", leave: end, microphones: [preview]), [])
    }

    func testKonturRequiresTheSameCentralToolbarForLeaveAndMicrophone() throws {
        let modules = MeetingCommunicationModuleHost.snapshot
        let profile = try XCTUnwrap(modules.registration(id: "kontur-talk")?.toolbar)
        let classes = [
            "center": ["content"], "otherCenter": ["content"],
            "side": ["side-panel"], "exit": ["wrapper", "_negative"],
            "device": ["wrapper", "_with-toggler", "_grayed"], "second": ["wrapper", "_with-toggler"]
        ]
        func control(_ parts: String...) -> Hierarchy.Control {
            .init(path: ["window", "frameCall", "stage"] + parts, ancestors: [])
        }
        func select(_ exits: [Hierarchy.Control], _ buttons: [Hierarchy.Control]) -> [Hierarchy.Control] {
            Hierarchy.localMicrophone(near: exits, among: buttons, toolbar: profile) { classes[$0] ?? [] }
        }
        let leave = control("center", "exit", "mainLeave", "buttonLeave")
        let mic = control("center", "device", "mainMic", "buttonMic")
        let duplicate = control("center", "second", "buttonSecondMic")
        let peer = control("center", "participant", "buttonPeerMic")
        let side = control("side", "device", "buttonSideMic")
        let other = control("otherCenter", "device", "buttonOtherMic")
        XCTAssertEqual(select([leave], [peer, side, mic, other]).map(\.path), [mic.path])
        XCTAssertEqual(select([leave], [duplicate]).map(\.path), [duplicate.path])
        XCTAssertTrue(select([leave], [peer, side, other]).isEmpty)
        XCTAssertTrue(select([leave], [mic, duplicate]).isEmpty)
        XCTAssertTrue(select([leave, leave], [mic]).isEmpty)
        XCTAssertTrue(select([control("side", "exit", "buttonLeave")], [side]).isEmpty)

        // Without the wrappers, even a participant action can look like the nearest sibling.
        let flatExit = control("buttonLeave")
        let flatPeer = control("participants", "buttonPeerMic")
        XCTAssertTrue(select([flatExit], [flatPeer]).isEmpty)
        XCTAssertTrue(select([control("center", "buttonLeave")], [mic]).isEmpty)
        let telemost = try XCTUnwrap(modules.registration(id: "yandex-telemost")?.toolbar)
        let flatMic = control("buttonMic")
        let pair = Hierarchy.localMicrophone(near: [flatExit], among: [flatMic], toolbar: telemost) { _ in [] }
        XCTAssertEqual(pair.map(\.path), [flatMic.path])
    }

    private func resolve(
        _ surface: Hierarchy.Surface, labels: [String], classes: (String) throws -> [String]
    ) throws -> CommunicationModuleEvidence? {
        let snapshot = CommunicationObservationSnapshot(
            bundleIdentifier: "com.google.Chrome",
            processID: 33,
            windowID: 4,
            documentURL: surface.document,
            controls: labels.map { CommunicationControlSnapshot(role: "AXButton", labels: [$0]) }
        )
        return try MeetingCommunicationAXProbe.resolve(snapshot, on: surface, modules: MeetingCommunicationModuleHost.snapshot, classes: classes)
    }

    func testKonturRechecksTheCentralPairWhenTheBrowserReusesEveryNode() throws {
        var tree = Tree(links: [
            "window": ["frameCall"], "frameCall": ["center"], "center": ["exit", "device"],
            "exit": ["mainLeave"], "mainLeave": ["buttonLeave"],
            "device": ["mainMic"], "mainMic": ["buttonMic"]
        ], urls: ["frameCall": "https://team.ktalk.ru/sample-room"])
        var classes = [
            "center": ["content"], "exit": ["wrapper", "_negative"],
            "device": ["wrapper", "_with-toggler", "_grayed"]
        ]
        let found = try XCTUnwrap(self.surface(&tree))
        let leave = try XCTUnwrap(found.controls.first { $0.path.last == "buttonLeave" })
        let mic = try XCTUnwrap(found.controls.first { $0.path.last == "buttonMic" })
        let toolbar = try XCTUnwrap(KonturTalkCommunicationModule.registration?.toolbar)
        let selected = Hierarchy.localMicrophone(near: [leave], among: [mic], toolbar: toolbar) { classes[$0] ?? [] }
        let cached = found.keeping([leave] + selected)
        XCTAssertEqual(cached.controls.count, 2)

        let unmuted = ["Leave meeting", "Turn off microphone"]
        var reads: [String] = []
        func sample(_ labels: [String]) throws -> CommunicationMicrophoneState? {
            reads.removeAll()
            return try self.resolve(cached, labels: labels) { node in
                reads.append(node)
                return classes[node] ?? []
            }?.microphoneState
        }
        XCTAssertEqual(try sample(["Leave meeting", "Turn on microphone"]), .muted)
        XCTAssertTrue(reads.contains("center"))
        classes["device"] = ["wrapper", "_with-toggler"]
        XCTAssertEqual(try sample(unmuted), .unmuted)
        XCTAssertEqual(Set(reads), ["center", "exit", "device", "mainLeave", "mainMic"])
        XCTAssertThrowsError(try sample(Array(unmuted.reversed())))
        XCTAssertEqual(try sample(["Leave meeting", "Turn off camera"]), .indeterminate)
        for (node, replacement) in [
            ("center", ["side-panel"]), ("center", ["_center"]),
            ("exit", ["wrapper"]), ("device", ["participant"]),
            ("device", ["wrapper", "_negative", "_with-toggler"])
        ] {
            let original = classes[node]
            classes[node] = replacement
            XCTAssertThrowsError(try sample(unmuted), node)
            XCTAssertThrowsError(try sample(["Leave meeting", "Turn on microphone"]), node)
            XCTAssertFalse(reads.isEmpty)
            classes[node] = original
        }
        XCTAssertThrowsError(try sample(unmuted + ["Turn off camera"]))
        XCTAssertThrowsError(try self.resolve(cached, labels: unmuted) { _ in throw CancellationError() }) {
            XCTAssertTrue($0 is CancellationError)
        }
        XCTAssertEqual(try sample(unmuted), .unmuted)
    }

    func testFlattenedCachedPathsCannotGrantKonturUnmute() throws {
        let leave = Hierarchy.Control(path: ["window", "frameCall", "stage", "buttonLeave"], ancestors: [])
        let peer = Hierarchy.Control(path: ["window", "frameCall", "stage", "participant", "buttonMic"], ancestors: [])
        let labels = ["Leave meeting", "Turn off microphone"]
        let url = "https://team.ktalk.ru/sample-room"
        let kontur = Hierarchy.Surface(document: url, urlFingerprint: url.hashValue, frames: ["frameCall"], controls: [leave, peer])
        XCTAssertThrowsError(try self.resolve(kontur, labels: labels) { _ in [] })
        XCTAssertThrowsError(try self.resolve(kontur.keeping([leave, leave]), labels: labels) { _ in
            XCTFail("One AX element cannot own both actions")
            return []
        })
    }

    func testKonturRecheckStopsAtSevenAncestorsPerControl() throws {
        let url = "https://team.ktalk.ru/sample-room"
        func sample(depth: Int) throws -> CommunicationMicrophoneState? {
            func control(_ marker: String) -> Hierarchy.Control {
                let wrappers = (0..<(depth - 2)).map { marker + String($0) }
                let path = ["window", "frameCall", "center", marker] + wrappers + [marker + "Button"]
                return .init(path: path, ancestors: [])
            }
            let pair = [control("_negative"), control("_with-toggler")]
            let surface = Hierarchy.Surface(document: url, urlFingerprint: url.hashValue, frames: ["frameCall"], controls: pair)
            var reads = 0
            defer { XCTAssertLessThanOrEqual(reads, 14) }
            return try self.resolve(surface, labels: ["Leave meeting", "Turn off microphone"]) { node in
                reads += 1
                return node == "center" ? ["content"] : [node]
            }?.microphoneState
        }
        XCTAssertEqual(try sample(depth: 7), .unmuted)
        XCTAssertThrowsError(try sample(depth: 8))
    }

    func testCachedUnmuteSkipsClassReadsWithoutARequiredSection() throws {
        let leave = Hierarchy.Control(path: ["window", "frameCall", "toolbar", "buttonLeave"], ancestors: [])
        let mic = Hierarchy.Control(path: ["window", "frameCall", "toolbar", "buttonMic"], ancestors: [])
        let cached = Hierarchy.Surface(document: self.room, urlFingerprint: self.room.hashValue, frames: ["frameCall"], controls: [leave, mic])
        let evidence = try self.resolve(cached, labels: ["Leave meeting", "Turn off microphone"]) { _ in
            XCTFail("Only a mandatory toolbar requires another class read")
            return []
        }
        XCTAssertEqual(evidence?.microphoneState, .unmuted)
    }

    func testNestedControlsBelongToOneRoomAndKeepOuterDocument() throws {
        var tree = Tree(links: ["window": ["frameTop"], "frameTop": ["buttonOther", "group"], "group": ["frameCall"],
                                "frameCall": ["buttonLeave", "buttonMic"]], urls: ["frameTop": self.room, "frameCall": self.room])
        let surface = try XCTUnwrap(self.surface(&tree))
        XCTAssertEqual(surface.document, self.room)
        XCTAssertEqual(surface.frames, ["frameTop", "frameCall"])
        XCTAssertEqual(Set(surface.controls.compactMap(\.path.last)), ["buttonLeave", "buttonMic"])
        XCTAssertTrue(try surface.stillOwnsFrames(reader: &tree))
        tree.urls["frameCall"] = self.room + "#another-call"
        XCTAssertFalse(try surface.stillOwnsFrames(reader: &tree))
        tree.urls["frameTop"] = tree.urls["frameCall"]
        XCTAssertFalse(try surface.stillOwnsFrames(reader: &tree), "Both frames navigated while the AX objects stayed alive")
    }

    func testSameURLDistinguishesReplacedDocumentsAndPreservesRediscovery() throws {
        func version(top: String, owner: String, microphone: String = "buttonMic") throws -> Hierarchy.DocumentVersion {
            var tree = Tree(links: ["window": [top], top: [owner], owner: ["buttonLeave", microphone]],
                            urls: [top: self.room, owner: self.room])
            return try XCTUnwrap(self.surface(&tree)?.documentVersion)
        }

        let original = try version(top: "frameTop", owner: "frameCall")
        XCTAssertEqual(try version(top: "frameTop", owner: "frameCall", microphone: "buttonRecreated"), original)
        XCTAssertNotEqual(try version(top: "frameSecondTab", owner: "frameSecondCall"), original)
        XCTAssertNotEqual(try version(top: "frameTop", owner: "frameReplacedCall"), original)
    }

    func testOuterDocumentAmbiguityAndControlsSplitAcrossFramesAreRejected() throws {
        var tree = Tree(links: ["window": ["frameTop", "frameOther"]], urls: ["frameTop": self.room, "frameOther": self.room])
        XCTAssertNil(try self.surface(&tree))
        tree.links = ["window": ["frameTop"], "frameTop": ["buttonLeave", "frameMic"], "frameMic": ["buttonMic"]]
        tree.urls["frameMic"] = self.room
        XCTAssertNil(try self.surface(&tree))
        tree.links["frameTop"] = ["frameOther", "frameMic"]
        tree.links["frameOther"] = ["buttonLeave"]
        XCTAssertNil(try self.surface(&tree))
    }

    func testOtherRoomsAndOriginsCannotSupplyControlsOrHideTheOuterToolbar() throws {
        for other in ["https://other.example/j/fixture", self.room + "2", self.room + "?room=2", self.room + "#room2", "about:blank"] {
            var tree = Tree(links: ["window": ["frameTop"], "frameTop": ["buttonLeave", "buttonMic", "frameOther"],
                                    "frameOther": ["frameMirror"], "frameMirror": ["buttonMute"]],
                            urls: ["frameTop": self.room, "frameOther": other, "frameMirror": self.room])
            let surface = try XCTUnwrap(self.surface(&tree))
            XCTAssertEqual(surface.frames, ["frameTop"])
            XCTAssertEqual(Set(surface.controls.compactMap(\.path.last)), ["buttonLeave", "buttonMic"])
            XCTAssertFalse(tree.containersRead.contains("frameOther"))
        }
    }

    private struct Page: MeetingCallPageElementReading {
        var tree = Tree(links: ["window": ["group"], "group": ["frameCall"], "frameCall": ["buttonLeave"]], urls: [:])
        var windowDocument: String?
        var frames = ["window": CGRect(x: 100, y: 50, width: 1400, height: 900), "frameCall": CGRect(x: 100, y: 137, width: 1400, height: 813)]
        var documentsRead = 0

        mutating func role(_ node: String) -> String { self.tree.role(node) }
        mutating func documentURL(_ node: String) -> String? { self.tree.documentURL(node) }
        mutating func children(_ node: String) -> [String] { self.tree.children(node) }
        mutating func identifier(_ node: String) -> String? { self.tree.identifier(node) }
        mutating func windowDocument(_ window: String) -> String? {
            self.documentsRead += 1
            return self.windowDocument
        }
        mutating func frame(_ node: String) -> CGRect? { self.frames[node] }
    }

    private func page() throws -> (page: Page, read: (inout Page) throws -> MeetingCallPageReading) {
        var page = Page()
        page.tree.urls["frameCall"] = self.room
        page.windowDocument = self.room
        let path = try XCTUnwrap(Hierarchy.outerDocument(in: "window", reader: &page))
        let surface = try XCTUnwrap(Hierarchy.surface(prefix: path, browserURL: self.room, reader: &page) { _, _ in true })
        page.tree.containersRead = []
        return (page, { try MeetingCallPageReader.reading(of: surface, at: path, reader: &$0) })
    }

    func testThePinnedPageGivesItsPlaceInsideTheWindow() throws {
        var (page, read) = try self.page()
        let area = CGRect(x: 0, y: 87, width: 1400, height: 813), size = CGSize(width: 1400, height: 900)
        XCTAssertEqual(try read(&page), .shown(windowSize: size, area: area))
        page.windowDocument = self.room + "?joined=1#chat"
        page.frames = page.frames.mapValues { $0.offsetBy(dx: -300, dy: 40) }
        XCTAssertEqual(try read(&page), .shown(windowSize: size, area: area), "The window may move")
        page.frames["frameCall"] = nil
        XCTAssertEqual(try read(&page), .unanswered)

        (page, read) = try self.page()
        page.tree.links["group"] = []
        XCTAssertEqual(try read(&page), .unanswered, "An incomplete tree is not another tab")
    }

    func testTheSameAddressInAnotherElementIsAnotherPage() throws {
        var (page, read) = try self.page()
        page.tree.links["group"] = ["frameOther"]
        page.tree.urls["frameOther"] = self.room
        XCTAssertEqual(try read(&page), .elsewhere)

        (page, read) = try self.page()
        page.tree.urls["frameCall"] = "https://telemost.yandex.ru/j/another"
        XCTAssertEqual(try read(&page), .elsewhere, "The element is reused for another address")
    }

    func testAPageWithChatsIsOfTheCallOnlyWhileItsLeaveButtonIsThere() throws {
        for endsWithButton in [false, true] {
            var page = Page()
            page.tree.links["frameCall"] = ["bar"]
            page.tree.links["bar"] = ["buttonLeave"]
            page.tree.urls["frameCall"] = self.room
            page.windowDocument = self.room
            let path = try XCTUnwrap(Hierarchy.outerDocument(in: "window", reader: &page))
            func surface() throws -> Hierarchy.Surface {
                var surface = try XCTUnwrap(Hierarchy.surface(prefix: path, browserURL: self.room, reader: &page) { _, _ in true })
                if endsWithButton { surface.leaveButton = surface.controls.first }
                return surface
            }
            let call = try surface()
            func isShown() throws -> Bool { try MeetingCallPageReader.reading(of: call, at: path, reader: &page) != .elsewhere }
            XCTAssertTrue(try isShown())
            page.tree.links["frameCall"] = ["bar", "chat"]
            XCTAssertTrue(try isShown(), "A chat beside the call")
            page.tree.links["bar"] = ["buttonAgain"]
            XCTAssertEqual(try isShown(), !endsWithButton)
            XCTAssertEqual(try surface().documentVersion == call.documentVersion, !endsWithButton, "The call is found anew by its new button")
            page.tree.links["frameCall"] = ["chat"]
            page.tree.links["bar"] = nil
            XCTAssertEqual(try isShown(), !endsWithButton, "Only the chat is left at the same address")
        }
    }

    func testWhileAnotherTabIsOpenOnlyTheAddressOfTheWindowIsRead() throws {
        var (page, read) = try self.page()
        for document in ["https://example.com/private", "https://telemost.yandex.ru/j/another", nil] {
            page.windowDocument = document
            page.documentsRead = 0
            XCTAssertEqual(try read(&page), .elsewhere)
            XCTAssertEqual(page.documentsRead, 1)
        }
        XCTAssertEqual(page.tree.containersRead, [])
    }
}
