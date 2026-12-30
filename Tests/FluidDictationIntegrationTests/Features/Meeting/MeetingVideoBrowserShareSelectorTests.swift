@testable import FluidVoice_Debug
import XCTest

final class MeetingVideoBrowserShareSelectorTests: XCTestCase {
    private typealias Fixture = MeetingVideoWindowFixture
    private static let area = CGRect(x: 300, y: 80, width: 1000, height: 700)
    private static let callArea = CGRect(x: 9, y: 30, width: 1305, height: 913)
    private let window = MeetingVideoSource.window(Fixture.shared)
    private var selector = MeetingVideoBrowserShareSelector()

    func testTheMarkedWindowIsTakenWhateverTheLanguageOfTheBar() {
        let titles = [
            "calls.example.com teilt ein Fenster.",
            "Приложению calls.example.com предоставлен доступ к вашему экрану.",
            "Приложение \"calls.example.com\" предоставило доступ",
            "calls.example.comがウィンドウを共有しています。",
            "Zorp blik CALLS.example.com",
        ]
        for title in titles {
            self.selector = .init()
            XCTAssertNil(self.source([], at: 0))
            XCTAssertEqual(self.source([Fixture.sharingBar(title)] + self.marked(), at: 1), self.window, title)
        }
    }

    func testABarOfAnotherPageIsNotOfThisCall() {
        for title in [
            nil, "", "Zorp blik", "other.example.com teilt", "evilcalls.example.com teilt", "evil.calls.example.com teilt", "evil-calls.example.com teilt",
            "calls.example.com.evil teilt", "calls.example.company teilt", "calls.example.com-evil teilt", "calls.example.com:8443 teilt",
        ] {
            self.selector = .init()
            XCTAssertNil(self.source([Fixture.picker()], at: 0), title ?? "no title")
            XCTAssertNil(self.source([Fixture.sharingBar(title)], at: 1), title ?? "no title")
            XCTAssertNil(self.source([Fixture.sharingBar(title)] + self.marked(), at: 2), title ?? "no title")
        }
    }

    func testWithoutExactlyOneBarNothingIsShared() {
        let foreign = Fixture.sharingBar(processID: 71), low = self.changed(Fixture.sharingBar(), layer: 0)
        for bars in [[], [foreign], [low], [Fixture.sharingBar(), Fixture.sharingBar("other.example.com", number: 41)]] {
            self.selector = .init()
            XCTAssertNil(self.source([], at: 0))
            for second in 1...4 { XCTAssertNil(self.source(bars + self.marked(), at: Double(second)), "\(bars.count)") }
        }
    }

    func testTheMarkIsFoundInTheCornerWhateverItsDistance() {
        for distance in [CGFloat(16), 10, 6] {
            self.selector = .init()
            XCTAssertNil(self.source([Fixture.sharedRow(Self.area)], at: 0))
            XCTAssertNil(self.source([Fixture.sharingBar(), Fixture.sharedRow(Self.area)], at: 1), "The mark can be late")
            let mark = Fixture.mark(at: Self.area, distance: distance)
            XCTAssertEqual(self.source([Fixture.sharingBar(), Fixture.sharedRow(Self.area), mark], at: 2), self.window, "\(distance)")
        }
        for distance in [CGFloat(0), 30, -10] {
            self.selector = .init()
            XCTAssertNil(self.source([], at: 0))
            XCTAssertNil(self.source([Fixture.sharingBar(), Fixture.sharedRow(Self.area), Fixture.mark(at: Self.area, distance: distance)], at: 1))
        }
    }

    func testOurOwnMarkOnTheCallWindowIsNotSharing() {
        let ours = [self.callRow(), self.callMark()], bar = Fixture.sharingBar(), again = [self.callRow(), self.callMark(number: 61)]
        XCTAssertNil(self.source(ours, at: 0))
        XCTAssertNil(self.source(ours + [bar], at: 1))
        XCTAssertNil(self.source(again + [bar], at: 2), "Another capture of the page has another mark")
        XCTAssertEqual(self.source(again + [bar] + self.marked(), at: 3), self.window)

        self.selector = .init()
        XCTAssertNil(self.source(ours + [Fixture.picker()], at: 0))
        XCTAssertNil(self.source(ours + [bar], at: 1))
        XCTAssertEqual(self.source(ours + [bar], at: 2), Fixture.browserScreen, "A mark from before the bar does not rule the screen out")

        self.selector = .init()
        let twin = self.browserRow(18, Self.callArea), away = self.callRow(Self.callArea.offsetBy(dx: 300, dy: 0))
        XCTAssertNil(self.source(ours + [twin], at: 0))
        XCTAssertNil(self.source(ours + [twin, bar], at: 1))
        XCTAssertNil(self.source([away, twin, self.callMark(), bar], at: 2), "Our mark that stays behind is not of the window under it")
    }

    func testTheCallWindowSharedAfterAScreenWasPickedRulesTheScreenOut() {
        let ours = [self.callRow(), self.callMark()], both = ours + [self.callMark(number: 61), Fixture.sharingBar()]
        XCTAssertNil(self.source(ours + [Fixture.picker()], at: 0))
        for second in 1...6 { XCTAssertNil(self.source(both, at: Double(second)), "Our mark is still there, so the new one is of the browser") }
        XCTAssertNil(self.source(ours + [Fixture.sharingBar()], at: 7))
    }

    func testAnyNewMarkOnTheCallWindowRulesTheScreenOut() {
        let row = self.callRow(), bar = Fixture.sharingBar(), new = self.callMark(number: 61)
        for before in [[row], [row, self.callMark()]] {
            for lists in [[[row, new, bar], [row, new, bar]], [[row, new, bar], [row, bar]], [[row, bar], [row, new, bar]]] {
                self.selector = .init()
                XCTAssertNil(self.source(before + [Fixture.picker()], at: 0))
                for (index, list) in (lists + [[row, bar], [row, bar]]).enumerated() {
                    XCTAssertNil(self.source(list, at: 1 + Double(index) * 0.4), "\(before.count) \(index)")
                }
            }
        }

        self.selector = .init()
        XCTAssertNil(self.source([row, Fixture.picker()], at: 0))
        XCTAssertNil(self.source([row, new, bar], at: 1))
        XCTAssertEqual(self.source([row, new, bar] + self.marked(), at: 2), self.window, "Another shared window is still taken")

        XCTAssertNil(self.source([row, Fixture.picker()], at: 3))
        XCTAssertNil(self.source([row, Fixture.sharingBar(number: 41)], at: 4))
        XCTAssertEqual(self.source([row, Fixture.sharingBar(number: 41)], at: 5), Fixture.browserScreen, "Only for that bar")
    }

    func testABarOfTheFirstListSharesSomethingUnknown() {
        let list = [Fixture.sharingBar(), Fixture.picker()] + self.marked()
        for second in 0...3 { XCTAssertNil(self.source(list, at: Double(second))) }
        XCTAssertNil(self.source(list + [Fixture.mark(at: Self.area, distance: 10, number: 93)], at: 4), "A later mark tells nothing either")

        self.selector = .init()
        XCTAssertNil(self.source([], at: 0))
        for second in 3...6 { XCTAssertNil(self.source(list, at: Double(second)), "Nobody looked when it appeared") }
    }

    func testAMarkMadeDuringASharedScreenChangesNothing() {
        XCTAssertNil(self.source([Fixture.picker()], at: 0))
        XCTAssertNil(self.source([Fixture.sharingBar()], at: 1))
        for second in 2...3 { XCTAssertEqual(self.source([Fixture.sharingBar()], at: Double(second)), Fixture.browserScreen) }
        XCTAssertEqual(self.source([Fixture.sharingBar()] + self.marked(), at: 4), Fixture.browserScreen, "Another program captures that window")
    }

    func testAMarkMadeLongAfterTheBarIsNotOfThisSharing() {
        XCTAssertNil(self.source([], at: 0))
        for second in 1...3 { XCTAssertNil(self.source([Fixture.sharingBar()], at: Double(second))) }
        XCTAssertNil(self.source([Fixture.sharingBar()] + self.marked(), at: 4), "The picker of the screen could be missed")
    }

    func testAnotherWindowOfTheBrowserIsShared() {
        let other = CGRect(x: 200, y: 120, width: 1100, height: 750), before = [self.callRow(), self.callMark(), self.browserRow(18, other)]
        let mark = Fixture.mark(at: other, distance: 10, number: 70, processID: 70)
        XCTAssertNil(self.source(before, at: 0))
        XCTAssertEqual(
            self.source(before + [mark, Fixture.sharingBar()], at: 1),
            .window(.init(windowID: 18, processID: 70, bundleIdentifier: Fixture.browser))
        )
    }

    func testAnyDoubtAboutTheMarkedWindowKeepsThePage() {
        let bar = Fixture.sharingBar(), row = Fixture.sharedRow(Self.area), other = Self.area.offsetBy(dx: 50, dy: 200)
        let lists = [
            [row, self.twin(Self.area), Fixture.mark(at: Self.area)],
            [row, self.twin(other), Fixture.mark(at: Self.area), Fixture.mark(at: other, number: 93)],
        ]
        for (index, list) in lists.enumerated() {
            self.selector = .init()
            XCTAssertNil(self.source([Fixture.picker()], at: 0))
            XCTAssertNil(self.source([bar] + list, at: 1), "\(index)")
            for second in 2...4 { XCTAssertNil(self.source([bar, row], at: Double(second)), "\(index): a window is shared, so never the screen") }
        }
        self.selector = .init()
        XCTAssertNil(self.source([row], at: 0))
        XCTAssertNil(self.source([bar, row, Fixture.mark(at: Self.area, processID: 78)], at: 1), "A mark of another program")
    }

    func testAMarkMadeBeforeTheBarIsNotOfThisSharing() {
        let list = [Fixture.sharingBar()] + self.marked()
        XCTAssertNil(self.source(self.marked(), at: 0))
        for second in 1...4 { XCTAssertNil(self.source(list, at: Double(second))) }
        self.selector = .init()
        XCTAssertNil(self.source([Fixture.picker()] + self.marked(), at: 0))
        XCTAssertNil(self.source(list, at: 1))
        XCTAssertEqual(self.source(list, at: 2), Fixture.browserScreen)
    }

    func testAMovedWindowIsKeptByItsMark() {
        let bar = Fixture.sharingBar(), far = Self.area.offsetBy(dx: 200, dy: 100), under = self.twin(Self.area.offsetBy(dx: 2, dy: 2))
        XCTAssertNil(self.source([], at: 0))
        XCTAssertEqual(self.source([bar] + self.marked(), at: 1), self.window)
        XCTAssertEqual(self.source([bar, Fixture.sharedRow(far), Fixture.mark(at: Self.area)], current: self.window, at: 2), self.window)
        XCTAssertNil(self.source([bar, Fixture.sharedRow(far), under, Fixture.mark(at: Self.area)], current: self.window, at: 3), "Over another window")
        XCTAssertEqual(self.source([bar, Fixture.sharedRow(far), under, Fixture.mark(at: far)], at: 4), self.window)
        XCTAssertNil(self.source([bar, under, Fixture.mark(at: under.frame, number: 94)], current: self.window, at: 5), "Only the window of the first mark")
        XCTAssertNil(self.source([Fixture.sharedRow(far), Fixture.mark(at: far)], current: self.window, at: 6), "The sharing is over")
    }

    func testTheScreenIsTakenOnlyAfterItsPicker() {
        let bar = Fixture.sharingBar(), row = Fixture.sharedRow(Self.area)
        for second in [0.0, 1] { XCTAssertNil(self.source([row, Fixture.picker()], at: second)) }
        XCTAssertNil(self.source([row, bar], at: 2), "The mark of a window can be late")
        for second in 3...8 { XCTAssertEqual(self.source([row, bar], at: Double(second)), Fixture.browserScreen) }
        XCTAssertNil(self.source([row], current: Fixture.browserScreen, at: 9))

        self.selector = .init()
        XCTAssertNil(self.source([row], at: 0))
        for second in 1...8 { XCTAssertNil(self.source([row, bar], at: Double(second)), "The picker was missed") }
        self.selector = .init()
        for (time, list) in [(0.0, [Fixture.picker()]), (1, []), (2.1, [bar]), (3.1, [bar])] { XCTAssertNil(self.source(list, at: time), "Too long ago") }
        self.selector = .init()
        XCTAssertNil(self.source([], at: 0))
        XCTAssertNil(self.source([bar, Fixture.picker()], at: 1))
        XCTAssertEqual(self.source([bar], at: 2), Fixture.browserScreen, "Both in one list")
        for second in 3...5 { XCTAssertNil(self.source([Fixture.sharingBar(number: 41)], at: Double(second)), "The picker belongs to one bar") }
    }

    func testAnythingElseIsNotThePicker() {
        let monitor = Fixture.monitor.frame
        for other in [
            Fixture.picker(monitor.insetBy(dx: 1, dy: 0)), Fixture.picker(bundle: "com.example.notes"), self.changed(Fixture.picker(), layer: 497),
        ] {
            self.selector = .init()
            XCTAssertNil(self.source([other], at: 0))
            for second in 1...3 { XCTAssertNil(self.source([Fixture.sharingBar()], at: Double(second))) }
        }
    }

    func testTheScreenNeedsOneMonitorAndASystemWithKnownSigns() {
        let second = MeetingVideoMonitor(displayID: 2, frame: .init(x: 1920, y: 0, width: 1920, height: 1080)), monitors = [Fixture.monitor, second]
        for (system, screens, isTaken) in [(27, [Fixture.monitor], true), (28, [Fixture.monitor], true), (26, [Fixture.monitor], false), (27, monitors, false)] {
            self.selector = .init()
            XCTAssertNil(self.source([Fixture.picker()], at: 0, system: system, monitors: screens))
            XCTAssertNil(self.source([Fixture.sharingBar()], at: 1, system: system, monitors: screens))
            let found = self.source([Fixture.sharingBar()], at: 2, system: system, monitors: screens)
            XCTAssertEqual(found, isTaken ? Fixture.browserScreen : nil, "\(system) \(screens.count)")
        }
        self.selector = .init()
        XCTAssertNil(self.source([Fixture.picker()], at: 0))
        XCTAssertNil(self.source([Fixture.sharingBar()], at: 1))
        XCTAssertEqual(self.source([Fixture.sharingBar()], at: 2), Fixture.browserScreen)
        XCTAssertNil(self.source([Fixture.sharingBar()], at: 3, monitors: monitors), "Another monitor was connected")
        XCTAssertEqual(self.source([Fixture.sharingBar()], at: 4), Fixture.browserScreen)

        self.selector = .init()
        XCTAssertNil(self.source([], at: 0, system: 26, monitors: monitors))
        XCTAssertEqual(self.source([Fixture.sharingBar()] + self.marked(), at: 1, system: 26, monitors: monitors), self.window)
    }

    func testAMarkedWindowRulesTheScreenOutUntilTheEndOfTheSharing() {
        let bar = Fixture.sharingBar()
        XCTAssertNil(self.source([Fixture.picker()], at: 0))
        XCTAssertNil(self.source([bar], at: 1))
        XCTAssertEqual(self.source([bar] + self.marked(), at: 2), self.window)
        for second in 3...9 { XCTAssertNil(self.source([bar], current: self.window, at: Double(second)), "Minimized, closed or in full screen") }
        XCTAssertNil(self.source([Fixture.picker()], at: 10))
        XCTAssertNil(self.source([Fixture.sharingBar(number: 41)], at: 11))
        XCTAssertEqual(self.source([Fixture.sharingBar(number: 41)], at: 12), Fixture.browserScreen)
    }

    func testTheSharingIsRememberedWhenItsBarIsMissingOnce() {
        let bar = Fixture.sharingBar(), second = Fixture.sharingBar("other.example.com", number: 41)
        XCTAssertNil(self.source([Fixture.picker()], at: 0))
        XCTAssertNil(self.source([bar], at: 1))
        XCTAssertEqual(self.source([bar], at: 2), Fixture.browserScreen)
        for (time, list) in [(3.0, []), (5, [bar, second])] {
            XCTAssertNil(self.source(list, at: time))
            XCTAssertEqual(self.source([bar], at: time + 1), Fixture.browserScreen)
        }

        self.selector = .init()
        XCTAssertNil(self.source([Fixture.picker()], at: 0))
        XCTAssertEqual(self.source([bar] + self.marked(), at: 1), self.window)
        XCTAssertNil(self.source([], at: 2))
        XCTAssertNil(self.source([bar], at: 3), "Still a window")
        XCTAssertEqual(self.source([bar] + self.marked(), at: 4), self.window)
    }

    private func marked() -> [MeetingVideoListedWindow] { [Fixture.sharedRow(Self.area), Fixture.mark(at: Self.area)] }

    private func callRow(_ area: CGRect = callArea) -> MeetingVideoListedWindow { self.browserRow(Fixture.browserWindow.windowID, area) }

    private func callMark(number: UInt32 = 60) -> MeetingVideoListedWindow { Fixture.mark(at: Self.callArea, distance: 10, number: number, processID: 70) }

    private func browserRow(_ number: UInt32, _ area: CGRect) -> MeetingVideoListedWindow {
        .init(window: .init(windowID: number, processID: 70, bundleIdentifier: Fixture.browser), layer: 0, frame: area, title: nil, isOnScreen: true)
    }

    private func twin(_ area: CGRect) -> MeetingVideoListedWindow {
        let window = MeetingCallWindow(windowID: 95, processID: Fixture.shared.processID, bundleIdentifier: Fixture.shared.bundleIdentifier)
        return .init(window: window, layer: 0, frame: area, title: nil, isOnScreen: true)
    }

    private func changed(_ window: MeetingVideoListedWindow, layer: Int) -> MeetingVideoListedWindow {
        .init(window: window.window, layer: layer, frame: window.frame, title: window.title, isOnScreen: true)
    }

    private func source(
        _ windows: [MeetingVideoListedWindow],
        current: MeetingVideoSource? = nil,
        at uptime: Double,
        system: Int = 27,
        monitors: [MeetingVideoMonitor] = [MeetingVideoWindowFixture.monitor]
    ) -> MeetingVideoSource? {
        guard let signs = MeetingCallPageBrowser.chrome.sharing else { return nil }
        return self.selector.source(
            page: Fixture.page,
            signs: signs,
            current: current,
            at: .init(uptime: uptime, windows: windows, monitors: monitors, systemVersion: system)
        )
    }
}
