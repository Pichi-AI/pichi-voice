import ApplicationServices
@testable import FluidVoice_Debug
import XCTest

@MainActor
final class MeetingVideoBrowserTabSelectorTests: XCTestCase {
    private typealias Fixture = MeetingVideoWindowFixture
    private typealias Bar = MeetingBrowserTab.Bar
    private var selector = MeetingVideoBrowserTabSelector()
    private var time = 0.0
    private let same = Fixture.tab(), other = Fixture.tab(18), third = Fixture.tab(element: 6)

    func testASharedTabInTheWindowOfTheCall() {
        self.choose()
        XCTAssertEqual(self.look([(self.same, .ofSharing)]), self.same, "Without a bar seen above the call")
        XCTAssertNil(self.look([(self.third, .other)]))
        XCTAssertNil(self.look([(self.fourth, .ofSharing)]), "Another tab needs another choice")
        XCTAssertEqual(self.look([(self.same, .ofSharing)]), self.same)
        XCTAssertNil(self.look([(self.call, .ofSharing)]), "Back in the call")
        XCTAssertEqual(self.look([(self.same, .ofSharing)]), self.same)
        for _ in 0..<3 { XCTAssertNil(self.look([(self.same, .absent)])) }
        XCTAssertNil(self.look([(self.same, .ofSharing)]), "The sharing was over")
    }

    func testASharedTabInAnotherWindow() {
        self.choose([(self.other, .absent)])
        let call = (self.call, Bar.ofSharing)
        XCTAssertEqual(self.look([call, (self.other, .ofSharing)]), self.other)
        XCTAssertNil(self.look([call, (Fixture.tab(18, element: 6), .other)]))
        XCTAssertNil(self.look([call, (self.other, .ofSharing)], windows: [17]), "Minimized or in another space")
        for _ in 0..<3 { XCTAssertEqual(self.look([call]), self.other, "The browser left its window out") }
        XCTAssertNil(self.look([call]))
        XCTAssertEqual(self.look([call, (self.other, .ofSharing), (Fixture.tab(19), .ofSharing)]), self.other)
        XCTAssertNil(self.look([call, (self.other, .other), (Fixture.tab(19), .ofSharing)]), "The sharing was moved to another tab")
        self.choose([(self.other, .other)], bar: .ofSharing)
        XCTAssertEqual(self.look([call, (self.other, .other), (Fixture.tab(19), .ofSharing)]), Fixture.tab(19), "Another choice")
    }

    func testATabThatIsOpenedLaterIsFoundWhenTheCallHasItsBar() {
        self.choose()
        for _ in 0..<8 { XCTAssertNil(self.look([(self.call, .ofSharing)])) }
        XCTAssertEqual(self.look([(self.same, .ofSharing)]), self.same)
        self.selector = .init()
        self.choose()
        self.time += 3
        XCTAssertNil(self.look([(self.same, .ofSharing)]), "Nobody saw the bar in time")
    }

    func testACommonBarAboveAllTabsIsNotSharing() {
        for tab in [self.same, self.other, self.third, self.fourth] {
            XCTAssertNil(self.look([(self.call, .ofSharing), (tab, .ofSharing)]))
            XCTAssertNil(self.look([(tab, .ofSharing)]))
        }
        self.choose(bar: .ofSharing)
        for tab in [self.same, self.third] { XCTAssertNil(self.look([(tab, .ofSharing)]), "It was there before the choice") }
        self.selector = .init()
        self.choose([(self.other, .ofSharing)])
        XCTAssertNil(self.look([(self.call, .ofSharing), (self.other, .ofSharing)]))
        self.selector = .init()
        self.choose()
        XCTAssertNil(self.look([(self.other, .ofSharing), (Fixture.tab(19), .ofSharing)]), "Only one tab can be shared")
    }

    func testACancelledChoiceIsNotSharing() {
        self.choose()
        for _ in 0..<3 { XCTAssertNil(self.look([(self.call, .absent), (self.other, .ofSharing)])) }
        XCTAssertFalse(self.selector.isUrgent)
        XCTAssertNil(self.look([(self.same, .ofSharing)]))
    }

    func testOnlyNewWindowsAreReadAndNotWithoutEnd() {
        XCTAssertTrue(self.selector.note([17], sharesWindow: false, Fixture.signs, at: 0))
        self.selector.accept(.init(tabs: [.init(page: self.call, bar: .absent)]), call: Fixture.page, [17], Fixture.signs, at: 0)
        XCTAssertFalse(self.selector.note([17], sharesWindow: false, Fixture.signs, at: 1))
        for second in 2...4 {
            XCTAssertTrue(self.selector.note([17, 50], sharesWindow: false, Fixture.signs, at: Double(second)))
            self.selector.accept(nil, call: Fixture.page, [17, 50], Fixture.signs, at: Double(second))
        }
        XCTAssertFalse(self.selector.note([17, 50], sharesWindow: false, Fixture.signs, at: 5))
    }

    private var call: MeetingCallPage { Fixture.tab(element: 1) }
    private let fourth = Fixture.tab(element: 7)

    private func choose(_ others: [(MeetingCallPage, Bar)] = [], bar: Bar = .absent) {
        self.look([(self.call, bar)] + others, picker: 50)
        XCTAssertEqual(self.selector.isUrgent, bar == .absent || !others.isEmpty)
    }

    @discardableResult
    private func look(_ tabs: [(MeetingCallPage, Bar)], picker: UInt32? = nil, windows: Set<UInt32> = [17, 18, 19]) -> MeetingCallPage? {
        self.time += 0.75
        let read = MeetingBrowserWindows(tabs: tabs.map { .init(page: $0.0, bar: $0.1) }, pickers: picker.map { [$0] } ?? [])
        let windows = windows.union(read.pickers)
        guard self.selector.note(windows, sharesWindow: false, Fixture.signs, at: self.time) else { return nil }
        self.selector.accept(read, call: Fixture.page, windows, Fixture.signs, at: self.time)
        return self.selector.tab(in: read, windows, Fixture.signs, at: self.time)
    }
}

@MainActor
final class MeetingBrowserTabTreeTests: XCTestCase {
    /// Has no way to give a label, a title or an address.
    private struct Browser: MeetingBrowserTabElementReading {
        struct Silent: Error {}
        var links = ["window": ["tabs", "toolbar", "bar", "holder"], "bar": ["stop", "hidden"], "holder": ["page"], "toolbar": ["reload"]]
        var roles = ["window": "AXWindow", "tabs": "AXTabGroup", "toolbar": "AXToolbar", "page": "AXWebArea", "toggle": "AXCheckBox"]
        var classes = ["stop": "MdTextButton", "hidden": "MdTextButton", "reload": "ReloadButton", "toggle": "ToggleButton"]
        var frames = [
            "window": CGRect(x: 100, y: 50, width: 1400, height: 900), "toolbar": CGRect(x: 100, y: 96, width: 1400, height: 41),
            "bar": CGRect(x: 100, y: 137, width: 1400, height: 56), "page": CGRect(x: 100, y: 193, width: 1400, height: 757),
            "stop": CGRect(x: 1000, y: 149, width: 120, height: 32),
        ]
        var silent: Set<String> = []
        var read: [String] = []

        mutating func tabRole(_ node: String) throws -> String {
            self.read.append(node)
            return self.roles[node] ?? (self.classes[node] == nil ? "AXGroup" : "AXButton")
        }

        func tabChildren(_ node: String) throws -> [String] {
            if self.silent.contains(node) { throw Silent() }
            return self.links[node] ?? []
        }

        func tabClasses(_ node: String) -> [String] { [self.classes[node] ?? ""] }
        func tabFrame(_ node: String) -> CGRect? { self.frames[node] }

        mutating func add(_ button: String, at frame: CGRect?, to parent: String = "bar") {
            self.links[parent, default: []].append(button)
            self.classes[button] = "MdTextButton"
            self.frames[button] = frame
        }
    }

    private let signs = MeetingVideoWindowFixture.signs

    func testOnlyAWindowAboveAllOthersIsLeftOut() {
        let small = CGRect(x: 1469, y: 602, width: 410, height: 384), browser = CGRect(x: 0, y: 40, width: 1400, height: 900)
        func record(_ id: Int, _ frame: CGRect, layer: Int, processID: Int = 70) -> [String: Any] {
            [
                kCGWindowNumber as String: id,
                kCGWindowOwnerPID as String: processID,
                kCGWindowLayer as String: layer,
                kCGWindowBounds as String: frame.dictionaryRepresentation as? [String: Any] ?? [:],
            ]
        }
        func isFloating(_ frame: CGRect, _ records: [[String: Any]]) throws -> Bool {
            let listed = try XCTUnwrap(MeetingCommunicationAXProbe.windowDescriptors(
                records,
                application: .init(bundleIdentifier: "com.google.Chrome", processID: 70, displayName: "Chrome"),
                processID: 70,
                boundWindowID: nil
            ))
            return MeetingBrowserTabTree.isFloating(frame, records, processID: 70, listed: listed)
        }
        let records = [record(1, browser, layer: 0), record(2, small, layer: 3)]
        XCTAssertTrue(try isFloating(small, records))
        XCTAssertFalse(try isFloating(browser, records))
        XCTAssertFalse(try isFloating(small, [record(1, browser, layer: 0)]), "An unknown window is not left out")
        XCTAssertFalse(try isFloating(small, records + [record(3, small, layer: 0)]))
        XCTAssertFalse(try isFloating(small, [record(2, small, layer: 3, processID: 71)]))
    }

    func testTheBarOfASharedTabHasTwoButtonsAndOfOthersMore() throws {
        var browser = Browser()
        XCTAssertEqual(try self.bar(&browser), .ofSharing)
        XCTAssertFalse(browser.read.contains("reload"), "The toolbar can hold many bookmarks")
        browser.frames["hidden"] = CGRect(x: 1130, y: 149, width: 30, height: 32)
        XCTAssertEqual(try self.bar(&browser), .ofSharing)
        browser.roles["bar"] = "AXToolbar"
        XCTAssertEqual(try self.bar(&browser), .ofSharing)
        browser.add("dialog", at: .init(x: 800, y: 700, width: 100, height: 32), to: "window")
        XCTAssertEqual(try self.bar(&browser), .ofSharing, "A dialog lies over the page")
        browser.add("switch", at: .init(x: 1170, y: 149, width: 200, height: 32))
        browser.add("view", at: nil)
        XCTAssertEqual(try self.bar(&browser), .other)
        browser.links["bar"] = ["stop"]
        XCTAssertEqual(try self.bar(&browser), .other, "A common bar with one button")
        browser.links["bar"] = []
        XCTAssertEqual(try self.bar(&browser), .absent)
        browser.links["bar"] = ["stop", "hidden"]
        browser.frames["stop"]?.origin.y = 93
        XCTAssertEqual(try self.bar(&browser), .other, "Not right above the page")
    }

    func testTheWindowOfAChoiceIsKnownByItsControls() throws {
        for parent in ["window", "tabs"] {
            var browser = Browser()
            browser.links = ["window": ["stop", "hidden", "tabs"]]
            browser.links[parent, default: []].append("toggle")
            guard case .picker = try MeetingBrowserTabTree.read("window", self.signs, reader: &browser) else { return XCTFail(parent) }
            browser.links["window"] = ["stop", "tabs"]
            browser.links["tabs"] = ["toggle"]
            guard case .other = try MeetingBrowserTabTree.read("window", self.signs, reader: &browser) else { return XCTFail(parent) }
            browser.links = ["window": ["stop", "hidden"]]
            guard case .other = try MeetingBrowserTabTree.read("window", self.signs, reader: &browser) else { return XCTFail(parent) }
        }
    }

    func testAnIncompleteTreeIsNotAnAnswer() throws {
        for node in ["window", "bar", "holder"] {
            var browser = Browser()
            browser.silent = [node]
            XCTAssertThrowsError(try self.bar(&browser), node)
        }
        var browser = Browser()
        browser.links["holder"] = []
        XCTAssertThrowsError(try self.bar(&browser), "A browser window without its page")
        browser.links["holder"] = ["page", "panel"]
        browser.roles["panel"] = "AXWebArea"
        XCTAssertThrowsError(try self.bar(&browser), "Two pages in one window")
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
        browser.links["bar"] = ["stop", "hidden"]
        browser.add("switch", at: .init(x: 1130, y: 149, width: 200, height: 32))
        XCTAssertEqual(try self.reading(&browser), .elsewhere, "Another tab is shared now")
    }

    private func bar(_ browser: inout Browser) throws -> MeetingBrowserTab.Bar? {
        browser.read = []
        guard case let .page(page) = try MeetingBrowserTabTree.read("window", self.signs, reader: &browser) else { return nil }
        return page.bar
    }

    private func reading(_ browser: inout Browser) throws -> MeetingCallPageReading {
        try MeetingBrowserTabTree.reading(of: "page", in: "window", self.signs, reader: &browser)
    }
}
