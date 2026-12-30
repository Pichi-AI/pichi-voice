import ApplicationServices
@testable import FluidVoice_Debug
import PichiCallObservation
import XCTest

final class MeetingVideoWindowSelectorTests: XCTestCase {
    private typealias Fixture = MeetingVideoWindowFixture

    func testTheOnlyCallIsChosenWhileJoinedOrOnHold() throws {
        for phase in [CommunicationCallState.inCall, .onHold] {
            var selector = try self.selector()
            selector.accept(.rows([Fixture.row(phase)]))
            XCTAssertEqual(selector.status, .source(.window(Fixture.window)), "\(phase)")
        }
        for phase in [CommunicationCallState.indeterminate, .prejoin, .ringing, .ended] {
            var selector = try self.selector()
            selector.accept(.rows([Fixture.row(phase)]))
            XCTAssertEqual(selector.status, .waiting, "\(phase)")
        }
    }

    func testNoCallOrTwoCallsWait() throws {
        for application in [nil, Fixture.selection(allInstances: true)] {
            var selector = try self.selector(application)
            selector.accept(.rows([]))
            XCTAssertEqual(selector.status, .waiting)
            selector.accept(.rows([Fixture.row(.inCall), Fixture.row(.onHold, windowID: 8, processID: 43)]))
            XCTAssertEqual(selector.status, .waiting)
            selector.accept(.rows([Fixture.row(.inCall), Fixture.row(.prejoin, windowID: 8, processID: 43)]))
            XCTAssertEqual(selector.status, .source(.window(Fixture.window)))
        }
    }

    func testOnlyTheRecordedProgramIsLookedAt() throws {
        let owners = [Fixture.owner(Fixture.calls, 42), Fixture.owner(Fixture.calls, 43), Fixture.owner(Fixture.other, 50),
                      Fixture.owner(Fixture.silent, 60), Fixture.owner(Fixture.browser, 70), Fixture.owner("com.example.unknown", 80)]
        let expected: [(MeetingApplicationIdentity?, [Int32])] = [
            (nil, [42, 43, 50]),
            (Fixture.selection(processID: 43), [43]),
            (Fixture.selection(), [42, 43]),
            (Fixture.selection(processID: 43, allInstances: true), [42, 43]),
            (Fixture.selection(processID: 99), [42, 43]),
            (Fixture.selection(Fixture.silent, processID: 60), []),
            (Fixture.selection(Fixture.browser, processID: 70), []),
        ]
        for (application, processes) in expected {
            XCTAssertEqual(try self.selector(application).candidates(among: owners).map(\.processID), processes, "\(String(describing: application))")
        }
        XCTAssertEqual(try self.selector(Fixture.selection(processID: 43)).candidates(among: [owners[2]]).count, 0)
    }

    func testACallOfAnotherProgramOrModuleIsNotTaken() throws {
        let strangers: [(MeetingApplicationIdentity?, MeetingCommunicationObservation)] = [
            (Fixture.selection(), Fixture.row(.inCall, bundle: Fixture.other, module: "other")),
            (nil, Fixture.row(.inCall, bundle: Fixture.silent, module: "silent")),
            (nil, Fixture.row(.inCall, bundle: Fixture.browser, module: "calls")),
            (nil, Fixture.row(.inCall, module: "silent")),
        ]
        for (application, row) in strangers {
            var selector = try self.selector(application)
            selector.accept(.rows([row]))
            XCTAssertEqual(selector.status, .waiting, "\(row.snapshot.bundleIdentifier) \(row.evidence.moduleID)")
        }
    }

    func testAModuleTakesPartOnlyWithTheFieldAndANativeProgram() throws {
        XCTAssertTrue(try self.selector().canFindWindow)
        XCTAssertTrue(try self.selector(Fixture.selection()).canFindWindow)
        XCTAssertFalse(try self.selector(Fixture.selection(Fixture.silent)).canFindWindow)
        XCTAssertFalse(try self.selector(Fixture.selection(Fixture.browser)).canFindWindow)
        XCTAssertFalse(try MeetingVideoWindowSelector(application: nil, modules: Fixture.modules(allowsVideo: false)).canFindWindow)
    }

    func testBuiltInModulesAllowVideoOnlyInTheirAppsAndChrome() {
        let modules = MeetingCommunicationModuleHost.snapshot
        XCTAssertEqual(modules.registrations.filter(\.allowsCallWindowVideo).map(\.module.descriptor.id), ["zoom", "microsoft-teams", "webex"])
        func canFind(_ bundle: String) -> Bool {
            MeetingVideoWindowSelector(application: Fixture.selection(bundle), modules: modules).canFindWindow
        }
        for bundle in ["us.zoom.xos", "com.microsoft.teams2", "Cisco-Systems.Spark", "com.google.Chrome"] { XCTAssertTrue(canFind(bundle), bundle) }
        for bundle in ["com.apple.Safari", "com.microsoft.edgemac", "com.tinyspeck.slackmacgap", "ru.keepcoder.Telegram"] { XCTAssertFalse(canFind(bundle), bundle) }
    }

    func testTheFrameTitleComesFromTheModuleOfTheProgram() throws {
        XCTAssertEqual(MeetingCommunicationModuleHost.snapshot.registrations.compactMap(\.sharingFrameTitle), ["Annotation - Zoom", "Sharing Indicator"])
        XCTAssertEqual(MeetingCommunicationModuleHost.snapshot.registration(id: "zoom")?.sharingFrameTitle, "Annotation - Zoom")
        XCTAssertEqual(MeetingCommunicationModuleHost.snapshot.registration(id: "microsoft-teams")?.sharingFrameTitle, "Sharing Indicator")
        var selector = try MeetingVideoWindowSelector(application: nil, modules: Fixture.modules(sharingFrameTitle: Fixture.frameTitle))
        let applications = [Fixture.selection(processID: 42), Fixture.selection(Fixture.other, processID: 50), Fixture.selection()]
        let program = MeetingVideoSharingProgram(processID: 42, bundleIdentifier: Fixture.calls, frameTitle: Fixture.frameTitle)
        XCTAssertEqual(selector.sharingPrograms(among: applications), [program])
        XCTAssertEqual(try self.selector().sharingPrograms(among: applications), [])

        XCTAssertTrue(selector.canFollowSharing)
        selector.accept(.accessibilityDenied)
        XCTAssertFalse(selector.canFollowSharing)
        selector.accept(.rows([Fixture.row(.inCall, bundle: Fixture.other, module: "other")]))
        XCTAssertNotNil(selector.window)
        XCTAssertFalse(selector.canFollowSharing)
        selector.accept(.windowGone)
        XCTAssertTrue(selector.canFollowSharing)
        selector.accept(.rows([Fixture.row(.inCall)]))
        XCTAssertTrue(selector.canFollowSharing)
    }

    func testOnlyTheProgramOfAFoundWindowIsACandidate() throws {
        var selector = try self.selector(), lookups = 0
        func owners() -> [MeetingProcessOwner] {
            lookups += 1
            return [Fixture.owner(Fixture.calls, 42), Fixture.owner(Fixture.calls, 43)]
        }
        XCTAssertEqual(selector.candidates(among: owners()).map(\.processID), [42, 43])
        selector.accept(.rows([Fixture.row(.inCall, processID: 43)]))
        XCTAssertEqual(selector.candidates(among: owners()).map(\.processID), [43])
        XCTAssertEqual(lookups, 1)
    }

    func testAChosenWindowSurvivesEverythingButAnExplicitEnd() throws {
        let kept: [MeetingVideoWindowSelector.Answer] = [
            .unknown, .rows([]), .rows([Fixture.row(.indeterminate)]), .rows([Fixture.row(.inCall)]), .rows([Fixture.row(.onHold)]),
            .rows([Fixture.row(.inCall, windowID: 8)]), .rows([Fixture.row(.ended, windowID: 8)]), .rows([Fixture.row(.ended, processID: 43)]),
        ]
        var selector = try self.selector()
        selector.accept(.rows([Fixture.row(.inCall)]))
        for answer in kept {
            selector.accept(answer)
            XCTAssertEqual(selector.status, .source(.window(Fixture.window)), "\(answer)")
        }
        let lost: [MeetingVideoWindowSelector.Answer] = [
            .windowGone, .rows([Fixture.row(.ended)]), .rows([Fixture.row(.prejoin)]), .rows([Fixture.row(.ringing)]),
        ]
        for answer in lost {
            selector.accept(.rows([Fixture.row(.inCall)]))
            XCTAssertEqual(selector.status, .source(.window(Fixture.window)))
            selector.accept(answer)
            XCTAssertEqual(selector.status, .waiting, "\(answer)")
        }
    }

    func testTheApplicationsWithCallVideoAreNamedByTheirModules() throws {
        XCTAssertEqual(MeetingCommunicationModuleHost.snapshot.callWindowVideoApplications, ["Zoom", "Microsoft Teams", "Cisco Webex"])
        XCTAssertEqual(MeetingCommunicationModuleHost.snapshot.sharingVideoApplications, ["Zoom", "Google Meet", "Microsoft Teams", "Яндекс Телемост", "Контур.Толк", "МТС Линк"])
        XCTAssertEqual(MeetingCommunicationModuleHost.snapshot.callPageVideoServices, ["Google Meet", "Microsoft Teams", "Cisco Webex", "Яндекс Телемост", "Контур.Толк", "МТС Линк"])
        XCTAssertEqual(try Fixture.modules(allowsVideo: false, sharingFrameTitle: Fixture.frameTitle).sharingVideoApplications, [])
        XCTAssertEqual(try Fixture.modules().callWindowVideoApplications, ["calls", "other"])
        XCTAssertEqual(try Fixture.modules(allowsVideo: false).callWindowVideoApplications, [])
    }

    func testOnlyWindowsWithTheirOwnFramesAreReadOneByOne() {
        func window(_ id: UInt32, _ frame: CGRect, layer: Int = 0, title: String? = nil) -> MeetingVideoListedWindow {
            .init(window: .init(windowID: id, processID: 42, bundleIdentifier: ""), layer: layer, frame: frame, title: title, isOnScreen: id != 2)
        }
        func separate(_ windows: [MeetingVideoListedWindow]) -> [UInt32]? { MeetingVideoWindowSelector.separateWindows(windows) }
        let area = CGRect(x: 604, y: 135, width: 1222, height: 764)
        let main = window(1, CGRect(x: 384, y: 97, width: 1536, height: 864)), call = window(2, area)
        XCTAssertEqual(separate([main, call, window(3, CGRect(x: 610, y: 141, width: 66, height: 20)), window(4, area, layer: 19)]), [1, 2])
        XCTAssertNil(separate([main, call, window(3, area.offsetBy(dx: 4, dy: -4))]))
        XCTAssertEqual(separate([main, call, window(3, area.offsetBy(dx: 5, dy: 0))]), [1, 2, 3])
        XCTAssertNil(separate([]))
        XCTAssertEqual(separate([window(1, area, title: "Chats"), window(2, area, title: "Call")]), [1, 2])
        for title in [nil, "", "Call"] { XCTAssertNil(separate([window(1, area, title: title), window(2, area, title: "Call")])) }
        let many = (0..<17).map { window(UInt32($0), area.offsetBy(dx: CGFloat($0) * 10, dy: 0)) }
        XCTAssertEqual(separate(Array(many.dropLast()))?.count, 16)
        XCTAssertNil(separate(many))
    }

    func testMissingAccessibilityIsItsOwnState() throws {
        var selector = try self.selector()
        selector.accept(.accessibilityDenied)
        XCTAssertEqual(selector.status, .accessibilityDenied)
        selector.accept(.unknown)
        XCTAssertEqual(selector.status, .waiting)
        selector.accept(.rows([Fixture.row(.inCall)]))
        selector.accept(.accessibilityDenied)
        XCTAssertEqual(selector.status, .accessibilityDenied)
    }

    func testAnInventedCallWithTheFlagIsFoundInItsBrowser() throws {
        for phase in [CommunicationCallState.inCall, .onHold] {
            var selector = try self.pageSelector()
            selector.accept(.rows([Fixture.pageRow(phase)]))
            XCTAssertEqual(selector.status, .source(.page(Fixture.page)), "\(phase)")
        }
        for phase in [CommunicationCallState.indeterminate, .prejoin, .ringing, .ended] {
            var selector = try self.pageSelector()
            selector.accept(.rows([Fixture.pageRow(phase)]))
            XCTAssertEqual(selector.status, .waiting, "\(phase)")
        }
        XCTAssertTrue(try self.pageSelector(Fixture.selection(Fixture.browser)).canFindWindow)
        let owners = [Fixture.owner(Fixture.browser, 70), Fixture.owner(Fixture.silent, 60)]
        XCTAssertEqual(try self.pageSelector().candidates(among: owners).map(\.processID), [70])
    }

    func testWithoutTheFlagTheBrowserIsLeftAlone() throws {
        var selector = try self.selector()
        selector.accept(.rows([Fixture.pageRow(.inCall)]))
        XCTAssertEqual(selector.status, .waiting)
        selector = try self.pageSelector()
        selector.accept(.rows([Fixture.pageRow(.inCall, module: "other")]))
        XCTAssertEqual(selector.status, .waiting, "The flag belongs to one service")
        let elsewhere = MeetingCallWindow(windowID: 17, processID: 70, bundleIdentifier: "com.example.browser2")
        selector.accept(.rows([Fixture.pageRow(.inCall, Fixture.page(elsewhere))]))
        XCTAssertEqual(selector.status, .waiting, "The browser is not in the list")
        XCTAssertFalse(try self.pageSelector(Fixture.selection(Fixture.other)).allowsPage(Fixture.browser), "Another program is recorded")

        let builtIn = MeetingCommunicationModuleHost.snapshot
        XCTAssertEqual(builtIn.registrations.filter(\.allowsCallPageVideo).map(\.module.descriptor.id), ["google-meet", "microsoft-teams", "webex", "yandex-telemost", "kontur-talk", "mts-link"])
        for registration in builtIn.registrations {
            XCTAssertEqual(registration.callPageVideoBrowsers, registration.allowsCallPageVideo ? [.chrome] : [], registration.module.descriptor.id)
        }
        XCTAssertEqual(builtIn.registrations.filter(\.callPageEndsWithLeaveButton).map(\.module.descriptor.id), ["microsoft-teams", "webex"])
    }

    func testBuiltInCallsAreFoundOnlyInChrome() throws {
        let calls = [("google-meet", "https://meet.google.com/abc-defg-hij"), ("yandex-telemost", "https://telemost.yandex.ru/j/12345678901234")]
        for (module, document) in calls {
            for (bundle, isFound) in [("com.google.Chrome", true), ("com.apple.Safari", false), ("com.microsoft.edgemac", false)] {
                let window = MeetingCallWindow(windowID: 17, processID: 70, bundleIdentifier: bundle), page = Fixture.page(window, document: document)
                var selector = MeetingVideoWindowSelector(application: nil, modules: MeetingCommunicationModuleHost.snapshot)
                selector.accept(.rows([Fixture.pageRow(.inCall, page, module: module)]))
                XCTAssertEqual(selector.status, isFound ? .source(.page(page)) : .waiting, "\(module) \(bundle)")
                XCTAssertEqual(selector.sharingSigns, isFound ? MeetingCallPageBrowser.chrome.sharing : nil)
            }
        }
        var selector = MeetingVideoWindowSelector(application: nil, modules: MeetingCommunicationModuleHost.snapshot)
        let zoom = Fixture.page(.init(windowID: 17, processID: 70, bundleIdentifier: "com.google.Chrome"), document: "https://app.zoom.us/wc/1/start")
        selector.accept(.rows([Fixture.pageRow(.inCall, zoom, module: "zoom")]))
        XCTAssertEqual(selector.status, .waiting, "Zoom in a browser stays out")
    }

    func testOnlyAConfirmedCallOfTheServiceIsRecordedInChrome() throws {
        func button(_ label: String, id: String? = nil, role: String = "AXButton") -> CommunicationControlSnapshot {
            .init(role: role, identifier: id, labels: [label])
        }
        let microphone = button("Выключить микрофон")
        typealias Case = (module: String, document: String, call: [CommunicationControlSnapshot], others: [[CommunicationControlSnapshot]])
        let calls: [Case] = [
            (
                "kontur-talk",
                "https://team.ktalk.ru/room",
                [button("Покинуть комнату"), microphone],
                [[button("Присоединиться"), microphone], [button("Присоединиться"), button("Покинуть комнату"), microphone], [button("Покинуть комнату")]]
            ),
            (
                "mts-link",
                "https://my.mts-link.ru/room",
                [button("Покинуть встречу"), button("Завершить встречу"), microphone],
                [[button("Завершить встречу"), microphone], [button("Присоединиться к встрече"), button("Завершить встречу"), microphone], [button("Проверить звук"), button("Покинуть встречу"), microphone]]
            ),
            (
                "webex",
                "https://web.webex.com/meetings",
                [button("Leave meeting", role: "AXPopUpButton"), microphone],
                [[button("Join meeting"), microphone], [button("Leave space")]]
            ),
            (
                "microsoft-teams",
                "https://teams.microsoft.com/v2/",
                [button("Verlassen", id: "hangup-button"), button("Leave"), button("Chat", id: "chat-button")],
                [[button("Leave"), button("Покинуть")], [button("Join now", id: "prejoin-join-button")], [button("Возобновить"), button("Ответить")]]
            ),
            (
                "microsoft-teams",
                "https://teams.live.com/v2/",
                [button("Verlassen", id: "hangup-button"), button("Leave"), button("Chat", id: "chat-button")],
                [[button("Leave"), button("Покинуть")], [button("Join now", id: "prejoin-join-button")], [button("Возобновить"), button("Ответить")]]
            ),
            // calls end
        ]
        let modules = MeetingCommunicationModuleHost.snapshot
        for (module, document, call, others) in calls {
            func status(_ controls: [CommunicationControlSnapshot], _ document: String, bundle: String = "com.google.Chrome") -> MeetingVideoWindowStatus {
                let window = MeetingCallWindow(windowID: 17, processID: 70, bundleIdentifier: bundle), page = Fixture.page(window, document: document)
                let snapshot = CommunicationObservationSnapshot(
                    bundleIdentifier: bundle,
                    processID: 70,
                    windowID: 17,
                    documentURL: document,
                    controls: controls
                )
                var selector = MeetingVideoWindowSelector(application: nil, modules: modules)
                selector.accept(.rows(modules.forCallVideo.resolve(snapshot).map {
                    [Fixture.pageRow($0.callState, page, module: $0.moduleID)]
                } ?? []))
                return selector.status
            }
            guard case let .source(.page(page)) = status(call, document) else {
                XCTFail("The call is not found: \(module)")
                continue
            }
            XCTAssertEqual(page.document, document)
            for controls in others + [[], [microphone]] { XCTAssertEqual(status(controls, document), .waiting, "\(module) \(controls)") }
            XCTAssertEqual(status(call, "https://example.com/room"), .waiting, module)
            for bundle in ["com.apple.Safari", "com.microsoft.edgemac"] { XCTAssertEqual(status(call, document, bundle: bundle), .waiting, module) }
        }
    }

    func testAPageWithChatsIsGivenUpWithoutItsLeaveButton() {
        let modules = MeetingCommunicationModuleHost.snapshot
        for registration in modules.registrations where registration.allowsCallPageVideo {
            let id = registration.module.descriptor.id
            let window = MeetingCallWindow(windowID: 17, processID: 70, bundleIdentifier: "com.google.Chrome"), page = Fixture.page(window)
            var selector = MeetingVideoWindowSelector(application: nil, modules: modules)
            selector.accept(.rows([Fixture.pageRow(.inCall, page, module: id)]))
            selector.accept(.rows([]))
            selector.accept(.unknown)
            XCTAssertEqual(selector.page, page, "\(id): nothing was read")
            selector.accept(.rows([Fixture.pageRow(.indeterminate, page, module: id)]))
            XCTAssertEqual(selector.status, registration.callPageEndsWithLeaveButton ? .waiting : .source(.page(page)), id)
        }
    }

    func testTwoCallsInWindowsOfTheBrowserWait() throws {
        let second = Fixture.page(.init(windowID: 18, processID: 70, bundleIdentifier: Fixture.browser))
        var selector = try self.pageSelector()
        selector.accept(.rows([Fixture.pageRow(.inCall), Fixture.pageRow(.inCall, second)]))
        XCTAssertEqual(selector.status, .waiting)
        selector.accept(.rows([Fixture.pageRow(.inCall), Fixture.row(.inCall)]))
        XCTAssertEqual(selector.status, .waiting, "A call in a program counts too")
        selector.accept(.rows([Fixture.pageRow(.inCall), Fixture.pageRow(.indeterminate, second)]))
        XCTAssertEqual(selector.status, .source(.page(Fixture.page)), "The other page has no call")
        var detected = Fixture.selection(Fixture.browser, processID: 70)
        detected.windowID = Fixture.browserWindow.windowID
        selector = try self.pageSelector(detected)
        selector.accept(.rows([Fixture.pageRow(.inCall), Fixture.pageRow(.inCall, second)]))
        XCTAssertEqual(selector.status, .waiting, "The detector does not tell which of two calls is recorded")
        selector.accept(.rows([Fixture.pageRow(.inCall)]))
        XCTAssertEqual(selector.status, .source(.page(Fixture.page)))
    }

    func testAPageThatIsNotShownIsLookedForByItsAddressOnly() throws {
        let window = MeetingCallWindow(windowID: 18, processID: 70, bundleIdentifier: Fixture.browser)
        let moved = Fixture.page(window), foreign = Fixture.page(window, document: "https://calls.example.com/another")
        var selector = try self.pageSelector()
        selector.accept(.rows([Fixture.pageRow(.inCall)]))
        selector.accept(.rows([Fixture.pageRow(.inCall, moved)]))
        XCTAssertEqual(selector.page, Fixture.page, "While the page is shown nothing replaces it")
        selector.notePage(isShown: false)
        for rows in [[], [Fixture.pageRow(.inCall, foreign)], [Fixture.pageRow(.inCall, moved), Fixture.pageRow(.inCall, foreign)]] {
            selector.accept(.rows(rows))
            XCTAssertEqual(selector.page, Fixture.page)
        }
        selector.accept(.rows([Fixture.pageRow(.ended, foreign)]))
        XCTAssertEqual(selector.page, Fixture.page, "The end of another call")
        selector.accept(.rows([Fixture.pageRow(.inCall, moved)]))
        XCTAssertEqual(selector.page, moved)
        XCTAssertTrue(selector.isPageShown)
        let another = Fixture.page(.init(windowID: 19, processID: 70, bundleIdentifier: Fixture.browser))
        selector.accept(.rows([Fixture.pageRow(.indeterminate, moved), Fixture.pageRow(.inCall, another)]))
        XCTAssertEqual(selector.page, moved, "A page without its buttons is not given up for another one")
        selector.accept(.rows([Fixture.pageRow(.ended, moved)]))
        XCTAssertEqual(selector.status, .waiting)
    }

    func testAPageThatIsNotShownIsSearchedForQuicklyAtFirst() throws {
        var selector = try self.pageSelector()
        selector.begin(at: 0)
        selector.accept(.rows([Fixture.pageRow(.inCall)]))
        XCTAssertFalse(selector.isDue(at: 9))
        XCTAssertTrue(selector.isDue(at: 10))
        selector.notePage(isShown: false)
        var requests: [Double] = []
        for second in stride(from: 9.0, through: 70, by: 1) where selector.isDue(at: second) {
            requests.append(second)
            selector.begin(at: second)
            selector.accept(.rows([]))
        }
        XCTAssertEqual(requests, Array(stride(from: 9.0, through: 39, by: 2)) + [49, 59, 69])
        selector.notePage(isShown: true)
        XCTAssertFalse(selector.isDue(at: 72))
    }

    private func pageSelector(_ application: MeetingApplicationIdentity? = nil) throws -> MeetingVideoWindowSelector {
        try .init(application: application, modules: Fixture.modules(allowsPage: true))
    }

    private func selector(_ application: MeetingApplicationIdentity? = nil) throws -> MeetingVideoWindowSelector {
        try .init(application: application, modules: Fixture.modules())
    }
}

nonisolated enum MeetingVideoWindowFixture {
    static let calls = "com.example.calls", other = "com.example.other", silent = "com.example.silent", browser = "com.example.browser"
    static let window = MeetingCallWindow(windowID: 7, processID: 42, bundleIdentifier: calls)

    static let frameTitle = "Example frame"
    static let shared = MeetingCallWindow(windowID: 90, processID: 77, bundleIdentifier: "com.example.notes")
    static let monitor = MeetingVideoMonitor(displayID: 1, frame: .init(x: 0, y: 0, width: 1920, height: 1080))
    static let display = MeetingVideoSource.display(.init(displayID: 1, callProcessID: 42, callBundleIdentifier: calls))
    static let browserScreen = MeetingVideoSource.display(
        .init(displayID: 1, callProcessID: 70, callBundleIdentifier: browser, hidesCall: false)
    )

    /// No language has these words.
    static func sharingBar(_ title: String? = "Zorp calls.example.com blik!", number: UInt32 = 40, processID: Int32 = 70) -> MeetingVideoListedWindow {
        let window = MeetingCallWindow(windowID: number, processID: processID, bundleIdentifier: browser)
        return .init(window: window, layer: 25, frame: .init(x: 700, y: 1000, width: 500, height: 50), title: title, isOnScreen: true)
    }

    static func picker(_ area: CGRect = monitor.frame, number: UInt32 = 80, bundle: String = "com.apple.controlcenter") -> MeetingVideoListedWindow {
        let window = MeetingCallWindow(windowID: number, processID: 30, bundleIdentifier: bundle)
        return .init(window: window, layer: 498, frame: area, title: nil, isOnScreen: true)
    }

    static func mark(
        at area: CGRect,
        distance: CGFloat = 16,
        number: UInt32 = 92,
        processID: Int32 = shared.processID
    ) -> MeetingVideoListedWindow {
        let window = MeetingCallWindow(windowID: number, processID: processID, bundleIdentifier: shared.bundleIdentifier)
        return .init(
            window: window,
            layer: 0,
            frame: .init(x: area.minX + distance, y: area.minY + distance, width: 66, height: 20),
            title: nil,
            isOnScreen: true
        )
    }

    static let callProgram = MeetingVideoSystemProgram(processID: 42, bundleIdentifier: calls)

    static func frame(
        _ area: CGRect = monitor.frame,
        processID: Int32 = 42,
        title: String = frameTitle,
        layer: Int = 96
    ) -> MeetingVideoListedWindow {
        let window = MeetingCallWindow(windowID: 91, processID: processID, bundleIdentifier: calls)
        return .init(window: window, layer: layer, frame: area, title: title, isOnScreen: true)
    }

    static func sharedRow(_ area: CGRect, bundle: String = shared.bundleIdentifier) -> MeetingVideoListedWindow {
        let window = MeetingCallWindow(windowID: Self.shared.windowID, processID: Self.shared.processID, bundleIdentifier: bundle)
        return .init(window: window, layer: 0, frame: area, title: nil, isOnScreen: true)
    }

    static let shownPage = MeetingCallPageReading.shown(windowSize: placedPage.windowSize, area: placedPage.area)
    static let browserWindow = MeetingCallWindow(windowID: 17, processID: 70, bundleIdentifier: browser)
    static let document = "https://calls.example.com/room"
    static let signs = MeetingCallPageBrowser.chrome.sharing!

    /// A tab has no address here, as in the reader.
    static func tab(_ windowID: UInt32 = 17, element: Int32 = 5) -> MeetingCallPage {
        .init(
            window: .init(windowID: windowID, processID: 70, bundleIdentifier: browser),
            document: "",
            version: .init(urlFingerprint: 0, frames: [AXUIElementCreateApplication(element)]),
            tabSigns: signs
        )
    }

    static func listed(_ window: MeetingCallWindow) -> MeetingVideoListedWindow {
        .init(window: window, layer: 0, frame: .init(x: 0, y: 0, width: 1400, height: 900), title: nil, isOnScreen: true)
    }

    /// The bar takes its height from the page.
    static let pageUnderBar = MeetingCallPageReading.shown(
        windowSize: placedPage.windowSize,
        area: .init(x: 0, y: 143, width: 1400, height: 757)
    )
    static let page = Self.page()
    static let placedPage: MeetingCallPage = {
        var page = Self.page
        page.windowSize = .init(width: 1400, height: 900)
        page.area = .init(x: 0, y: 87, width: 1400, height: 813)
        return page
    }()

    /// Another element is another process here: nothing asks these elements for anything.
    static func page(_ window: MeetingCallWindow = browserWindow, document: String = document, element: Int32 = 1) -> MeetingCallPage {
        .init(window: window, document: document, version: .init(urlFingerprint: document.hashValue, frames: [AXUIElementCreateApplication(element)]))
    }

    static func pageRow(_ phase: CommunicationCallState, _ page: MeetingCallPage = page, module: String = "calls") -> MeetingCommunicationObservation {
        .init(
            snapshot: .init(
                bundleIdentifier: page.window.bundleIdentifier,
                processID: page.window.processID,
                windowID: page.window.windowID,
                documentURL: page.document
            ),
            evidence: .init(moduleID: module, callState: phase),
            acquiredAtHostTime: 0,
            documentVersion: page.version
        )
    }

    static func modules(allowsVideo: Bool = true, allowsPage: Bool = false, sharingFrameTitle: String? = nil) throws -> MeetingCommunicationModuleSnapshot {
        let registrations = try [("calls", Self.calls), ("other", Self.other), ("silent", Self.silent)].map { id, bundle in
            let descriptor = CommunicationModuleDescriptor(
                id: id,
                displayName: id,
                nativeBundleIdentifiers: [bundle],
                browserBundleIdentifiers: [Self.browser],
                urlRules: [.init(host: "\(id).example.com")],
                callRules: .init(
                    connected: [.init(labels: ["Leave"])],
                    ended: [.init(labels: ["Rejoin"])],
                    ringing: [.init(labels: ["Answer"])],
                    held: [.init(labels: ["Resume"])],
                    prejoin: [.init(labels: ["Join"])]
                )
            )
            return MeetingCommunicationModuleRegistration(
                module: try SemanticCommunicationModule(descriptor: descriptor),
                allowsCallWindowVideo: allowsVideo && id != "silent",
                allowsCallPageVideo: allowsPage && id == "calls",
                callPageVideoBrowsers: [.init(bundleIdentifier: Self.browser, sharing: MeetingCallPageBrowser.chrome.sharing)],
                sharingFrameTitle: id == "calls" ? sharingFrameTitle : nil
            )
        }
        return .init(registry: try .init(modules: registrations.map(\.module)), registrations: registrations)
    }

    static func selection(_ bundle: String = calls, processID: Int32? = nil, allInstances: Bool? = nil) -> MeetingApplicationIdentity {
        var application = MeetingApplicationIdentity(bundleIdentifier: bundle, processID: processID, displayName: "Example")
        application.capturesAllInstances = allInstances
        return application
    }

    static func owner(_ bundle: String, _ processID: Int32) -> MeetingProcessOwner {
        .init(processID: processID, bundleIdentifier: bundle, bundlePath: "/Applications/Example.app")
    }

    static func row(
        _ phase: CommunicationCallState,
        windowID: UInt32 = 7,
        processID: Int32 = 42,
        bundle: String = calls,
        module: String = "calls"
    ) -> MeetingCommunicationObservation {
        .init(
            snapshot: .init(bundleIdentifier: bundle, processID: processID, windowID: windowID),
            evidence: .init(moduleID: module, callState: phase),
            acquiredAtHostTime: 0
        )
    }
}
