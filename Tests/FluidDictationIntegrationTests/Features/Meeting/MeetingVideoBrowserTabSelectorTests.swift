import ApplicationServices
@testable import FluidVoice_Debug
import XCTest

@MainActor
final class MeetingVideoBrowserTabSelectorTests: XCTestCase {
    private typealias Fixture = MeetingVideoWindowFixture
    private typealias Bar = MeetingBrowserTab.Bar
    private var selector = MeetingVideoBrowserTabSelector()
    private var time = 0.0
    private var current: MeetingCallPage?
    private let same = Fixture.tab(), other = Fixture.tab(18), third = Fixture.tab(element: 6)

    func testASharedTabInTheWindowOfTheCall() {
        self.beginSharing()
        XCTAssertNil(self.look([(self.call, .single)]), "The call is still open")
        XCTAssertEqual(self.look([(self.same, .single)]), self.same)
        XCTAssertNil(self.look([(self.third, .other)]), "A third tab")
        XCTAssertEqual(self.look([(self.same, .single)]), self.same)
        XCTAssertNil(self.look([(self.call, .single)]), "Back in the call")
        for _ in 0..<5 { XCTAssertNil(self.look([(self.third, .other)])) }
        XCTAssertEqual(self.look([(self.same, .single)]), self.same)
    }

    func testASharedTabInAnotherWindow() {
        self.beginSharing()
        let call = (self.call, Bar.single)
        XCTAssertEqual(self.look([call, (self.other, .single)]), self.other)
        XCTAssertNil(self.look([call, (Fixture.tab(18, element: 6), .other)]))
        XCTAssertEqual(self.look([call, (self.other, .single), (Fixture.tab(19), .other)]), self.other)
        XCTAssertNil(self.look([call, (self.other, .single)], onScreen: [17]), "Minimized or in another space")
        XCTAssertNil(self.look([call, (self.other, .single), (Fixture.tab(19), .single)]), "Only one of them can be shared")
        let opened = Fixture.tab(18, element: 12)
        XCTAssertEqual(self.look([call, (opened, .single)]), opened, "Another page in the shared tab")
        XCTAssertEqual(self.look([(self.third, .other), (opened, .single)]), opened, "The call is hidden behind another tab")
    }

    func testTheBrowserCanLeaveTheWindowOutForAMoment() {
        self.beginSharing()
        XCTAssertEqual(self.look([(self.call, .single), (self.other, .single)]), self.other)
        for _ in 0..<3 { XCTAssertEqual(self.look([(self.call, .single)]), self.other) }
        XCTAssertNil(self.look([(self.call, .single)]))
        XCTAssertEqual(self.look([(self.call, .single), (self.other, .single)]), self.other)
        XCTAssertNil(self.look([(self.call, .single)], onScreen: [17]))
    }

    func testTheEndOfTheSharing() {
        self.beginSharing()
        XCTAssertEqual(self.look([(self.same, .single)]), self.same)
        for _ in 0..<3 { XCTAssertNil(self.look([(self.same, .absent)])) }
        XCTAssertNil(self.look([(self.same, .single)]), "A later bar is of something else")
        self.note(87)
        XCTAssertFalse(self.selector.isExpected)
        XCTAssertNil(self.look([(self.same, .single)]))

        self.beginSharing()
        XCTAssertEqual(self.look([(self.call, .single), (self.other, .single)]), self.other)
        self.note(87)
        XCTAssertNil(self.look([(self.call, .absent), (self.other, .single)]))
    }

    func testABarThatIsNotAboveTheCallIsNotSharing() {
        self.note(87)
        XCTAssertFalse(self.selector.isExpected)
        for _ in 0..<3 {
            XCTAssertNil(self.look([(self.same, .single)]))
            XCTAssertNil(self.look([(self.call, .absent), (self.other, .single)]))
        }
        self.selector = .init()
        self.beginSharing()
        XCTAssertNil(self.look([(self.call, .other), (self.other, .single)]), "Another page shares, or two bars are there")
        XCTAssertNil(self.look([(self.same, .single)]))

        self.selector = .init()
        self.beginSharing()
        self.time += 3
        XCTAssertNil(self.look([(self.same, .single)]), "Nobody looked when the tab was opened")
        self.note(143)
        XCTAssertNil(self.look([(self.call, .single)]))
        XCTAssertEqual(self.look([(self.same, .single)]), self.same, "The bar was seen above the call later")
    }

    func testSomethingElseThatMovesThePageIsNotTheBar() {
        for top in [120.0, 143, 200] {
            self.selector = .init()
            self.note(87)
            XCTAssertTrue(self.note(top))
            XCTAssertTrue(self.selector.isExpected)
            for _ in 0..<2 { XCTAssertNil(self.look([(self.call, .absent), (self.other, .single)])) }
            XCTAssertFalse(self.selector.isExpected, "\(top)")
        }
        self.selector = .init()
        self.note(87)
        self.note(124)
        XCTAssertNil(self.look([(self.same, .single)]), "The bar has not been seen whole")
    }

    func testSharingFromBeforeTheRecordingIsNotKnown() {
        for _ in 0..<3 {
            self.note(143)
            XCTAssertFalse(self.selector.isExpected)
            XCTAssertNil(self.look([(self.same, .single)]))
        }
        self.beginSharing()
        XCTAssertEqual(self.look([(self.same, .single)]), self.same, "The next one is")
    }

    private var call: MeetingCallPage { Fixture.tab(element: 1) }

    private func beginSharing() {
        self.note(87)
        XCTAssertTrue(self.note(124))
        XCTAssertTrue(self.note(143))
        XCTAssertFalse(self.note(143))
        XCTAssertTrue(self.selector.isExpected)
    }

    @discardableResult
    private func note(_ top: CGFloat) -> Bool {
        self.time += 0.1
        return self.selector.noteCall(top: top, Fixture.signs, at: self.time)
    }

    private func look(_ tabs: [(MeetingCallPage, Bar)], onScreen: Set<UInt32> = [17, 18, 19]) -> MeetingCallPage? {
        self.time += 0.75
        self.current = self.selector.tab(
            in: tabs.map { .init(page: $0.0, bar: $0.1) },
            call: Fixture.page,
            current: self.current,
            onScreen: onScreen,
            Fixture.signs,
            at: self.time
        )
        return self.current
    }
}

@MainActor
final class MeetingBrowserTabTreeTests: XCTestCase {
    /// Has no way to give a label, a title or an address: whoever asks for one fails.
    private struct Browser: MeetingBrowserTabElementReading {
        struct Asked: Error {}
        var links = ["window": ["tabs", "toolbar", "bar", "holder"], "bar": ["stop"], "holder": ["page"], "toolbar": ["reload"]]
        var roles = ["window": "AXWindow", "tabs": "AXTabGroup", "toolbar": "AXToolbar", "page": "AXWebArea"]
        var buttons = ["stop": "MdTextButton", "reload": "ReloadButton"]
        var frames = [
            "window": CGRect(x: 100, y: 50, width: 1400, height: 900), "toolbar": CGRect(x: 100, y: 96, width: 1400, height: 41),
            "bar": CGRect(x: 100, y: 137, width: 1400, height: 56), "page": CGRect(x: 100, y: 193, width: 1400, height: 757),
            "stop": CGRect(x: 1000, y: 149, width: 120, height: 32),
        ]
        var read: [String] = []

        mutating func role(_ node: String) -> String {
            self.read.append(node)
            return self.roles[node] ?? (self.buttons[node] == nil ? "AXGroup" : "AXButton")
        }

        func children(_ node: String) -> [String] { self.links[node] ?? [] }
        func classes(_ node: String) -> [String] { [self.buttons[node] ?? ""] }
        func frame(_ node: String) -> CGRect? { self.frames[node] }
        func documentURL(_ node: String) throws -> String? { throw Asked() }
        func identifier(_ node: String) throws -> String? { throw Asked() }
        func windowDocument(_ window: String) throws -> String? { throw Asked() }

        mutating func add(_ button: String, at frame: CGRect?, to parent: String = "bar") {
            self.links[parent, default: []].append(button)
            self.buttons[button] = "MdTextButton"
            self.frames[button] = frame
        }
    }

    private let signs = MeetingVideoWindowFixture.signs

    func testTheBarOfASharedTabHasOneButton() throws {
        var browser = Browser()
        XCTAssertEqual(try self.bar(&browser), .single)
        XCTAssertFalse(browser.read.contains("reload"), "The toolbar can hold many bookmarks")
        browser.roles["bar"] = "AXToolbar"
        XCTAssertEqual(try self.bar(&browser), .single)
        let second = CGRect(x: 1130, y: 149, width: 200, height: 32)
        browser.add("switch", at: second)
        XCTAssertEqual(try self.bar(&browser), .other)
        browser.buttons["switch"] = "CloseImageButton"
        XCTAssertEqual(try self.bar(&browser), .single)
        browser.links["bar"] = []
        XCTAssertEqual(try self.bar(&browser), .absent)
    }

    func testOnlyAButtonRightAboveThePageCounts() throws {
        var browser = Browser()
        browser.add("dialog", at: .init(x: 800, y: 700, width: 100, height: 32), to: "window")
        XCTAssertEqual(try self.bar(&browser), .single, "A dialog lies over the page")
        browser.add("higher", at: .init(x: 1000, y: 93, width: 120, height: 32), to: "window")
        XCTAssertEqual(try self.bar(&browser), .other, "Two bars, one above another")
        browser.links["bar"] = []
        XCTAssertEqual(try self.bar(&browser), .other)
    }

    func testADoubtIsNotAnAnswer() throws {
        var browser = Browser()
        browser.frames["stop"] = nil
        XCTAssertThrowsError(try self.bar(&browser))
        browser = Browser()
        browser.links["holder"] = ["page", "panel"]
        browser.roles["panel"] = "AXWebArea"
        XCTAssertThrowsError(try self.bar(&browser), "Two pages in one window")
        browser = Browser()
        browser.links["holder"] = []
        XCTAssertNil(try self.bar(&browser))
        XCTAssertEqual(try self.reading(&browser), .unanswered)
    }

    func testThePageAndItsBarAreConfirmedTogether() throws {
        var browser = Browser()
        let shown = MeetingCallPageReading.shown(windowSize: .init(width: 1400, height: 900), area: .init(x: 0, y: 143, width: 1400, height: 757))
        XCTAssertEqual(try self.reading(&browser), shown)
        browser.links["holder"] = ["another"]
        browser.roles["another"] = "AXWebArea"
        browser.frames["another"] = browser.frames["page"]
        XCTAssertEqual(try self.reading(&browser), .elsewhere)
        browser = Browser()
        browser.links["bar"] = []
        XCTAssertEqual(try self.reading(&browser), .elsewhere, "The sharing is over")
        browser = Browser()
        browser.add("switch", at: .init(x: 1130, y: 149, width: 200, height: 32))
        XCTAssertEqual(try self.reading(&browser), .elsewhere, "Another tab is shared now")
    }

    private func bar(_ browser: inout Browser) throws -> MeetingBrowserTab.Bar? {
        browser.read = []
        return try MeetingBrowserTabTree.read("window", self.signs, reader: &browser)?.bar
    }

    private func reading(_ browser: inout Browser) throws -> MeetingCallPageReading {
        try MeetingBrowserTabTree.reading(of: "page", in: "window", self.signs, reader: &browser)
    }
}
