@testable import FluidVoice_Debug
import XCTest

final class MeetingVideoBrowserShareSelectorTests: XCTestCase {
    private typealias Fixture = MeetingVideoWindowFixture
    private static let area = CGRect(x: 300, y: 80, width: 1000, height: 700)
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
            XCTAssertEqual(self.source([Fixture.sharingBar(title)] + self.marked(), at: 0), self.window, title)
        }
    }

    func testABarOfAnotherPageIsNotOfThisCall() {
        for title in [
            nil, "", "Zorp blik", "other.example.com teilt", "evilcalls.example.com teilt", "evil.calls.example.com teilt", "evil-calls.example.com teilt",
            "calls.example.com.evil teilt", "calls.example.company teilt", "calls.example.com-evil teilt", "calls.example.com:8443 teilt",
        ] {
            self.selector = .init()
            for second in 0...5 {
                XCTAssertNil(self.source([Fixture.sharingBar(title)] + self.marked(), at: Double(second)), title ?? "no title")
                XCTAssertNil(self.source([Fixture.sharingBar(title)], at: Double(second)), title ?? "no title")
            }
        }
    }

    func testWithoutExactlyOneBarNothingIsShared() {
        let foreign = Fixture.sharingBar(processID: 71), low = self.moved(Fixture.sharingBar(), layer: 0)
        for bars in [[], [foreign], [low], [Fixture.sharingBar(), Fixture.sharingBar("other.example.com", number: 41)]] {
            for second in 0...4 { XCTAssertNil(self.source(bars + self.marked(), at: Double(second)), "\(bars.count)") }
        }
    }

    func testAnyDoubtAboutTheMarkedWindowKeepsThePage() {
        let bar = Fixture.sharingBar(), row = Fixture.sharedRow(Self.area)
        let twin = MeetingVideoListedWindow(
            window: .init(windowID: 95, processID: Fixture.shared.processID, bundleIdentifier: Fixture.shared.bundleIdentifier),
            layer: 0,
            frame: Self.area,
            title: nil,
            isOnScreen: true
        )
        let lists: [[MeetingVideoListedWindow]] = [
            [row, twin, Fixture.mark(at: Self.area)],
            [row, Fixture.mark(at: Self.area, processID: 78)],
            [row, Fixture.mark(at: Self.area.offsetBy(dx: 4, dy: 0))],
            [Fixture.mark(at: Self.area)],
        ]
        for (index, list) in lists.enumerated() {
            self.selector = .init()
            for second in 0...5 { XCTAssertNil(self.source([bar] + list, at: Double(second)), "\(index)") }
            for second in 6...12 { XCTAssertNil(self.source([bar, row], at: Double(second)), "\(index): a window is shared, so never the screen") }
        }
        let other = Self.area.offsetBy(dx: 50, dy: 200), second = self.moved(twin, frame: other)
        self.selector = .init()
        XCTAssertNil(self.source([bar, row, second, Fixture.mark(at: Self.area), Fixture.mark(at: other, number: 93)], at: 0), "Two marks")
        self.selector = .init()
        XCTAssertEqual(self.source([bar, row, Fixture.mark(at: Self.area.offsetBy(dx: 3, dy: -3))], at: 0), self.window)
    }

    func testAMovedWindowIsKeptByItsNumberWhileItsMarkIsThere() {
        let bar = Fixture.sharingBar(), far = Self.area.offsetBy(dx: 200, dy: 100)
        XCTAssertEqual(self.source([bar] + self.marked(), at: 0), self.window)
        XCTAssertEqual(self.source([bar, Fixture.sharedRow(far), Fixture.mark(at: Self.area)], current: self.window, at: 1), self.window)
        XCTAssertNil(self.source([bar, Fixture.sharedRow(far), Fixture.mark(at: Self.area, processID: 78)], current: self.window, at: 2))
        XCTAssertNil(self.source([Fixture.sharedRow(far), Fixture.mark(at: Self.area)], current: self.window, at: 3), "The sharing is over")
    }

    func testTheScreenIsTakenOnlyAfterTwoSecondsWithoutAMark() {
        let bar = Fixture.sharingBar(), row = Fixture.sharedRow(Self.area)
        for second in [0.0, 1, 1.9] { XCTAssertNil(self.source([bar, row], at: second)) }
        XCTAssertEqual(self.source([bar, row], at: 2), Fixture.browserScreen)
        XCTAssertEqual(self.source([bar, row], current: Fixture.browserScreen, at: 3), Fixture.browserScreen)
        XCTAssertNil(self.source([row], current: Fixture.browserScreen, at: 4))
        XCTAssertNil(self.source([Fixture.sharingBar(number: 41), row], at: 5), "Another bar starts from the beginning")

        self.selector = .init()
        for second in [0.0, 1] { XCTAssertNil(self.source([bar, row], at: second)) }
        self.selector.noAnswer()
        for second in [2.0, 3] { XCTAssertNil(self.source([bar, row], at: second), "The lists have to follow each other") }
        XCTAssertNil(self.source([bar, row], at: 8))
        XCTAssertNil(self.source([bar, row], at: 9))
        XCTAssertEqual(self.source([bar, row], at: 10), Fixture.browserScreen)
    }

    func testAMarkSeenOnceRulesTheScreenOutUntilTheBarIsGone() {
        let bar = Fixture.sharingBar(), row = Fixture.sharedRow(Self.area)
        XCTAssertNil(self.source([bar, row], at: 0))
        XCTAssertEqual(self.source([bar] + self.marked(), at: 1.8), self.window, "The mark can be late")
        for second in 2...30 { XCTAssertNil(self.source([bar], current: self.window, at: Double(second)), "Minimized, closed or in full screen") }
        XCTAssertNil(self.source([], at: 31))
        for second in [32.0, 33] { XCTAssertNil(self.source([bar], at: second)) }
        XCTAssertEqual(self.source([bar], at: 34), Fixture.browserScreen)
    }

    func testTheScreenIsNotTakenOnAnOlderSystemOrWithSeveralMonitors() {
        let second = MeetingVideoMonitor(displayID: 2, frame: .init(x: 1920, y: 0, width: 1920, height: 1080))
        for (system, monitors) in [(26, [Fixture.monitor]), (27, [Fixture.monitor, second]), (27, [])] {
            self.selector = .init()
            for time in 0...6 { XCTAssertNil(self.source([Fixture.sharingBar()], at: Double(time), system: system, monitors: monitors)) }
            XCTAssertEqual(self.source([Fixture.sharingBar()] + self.marked(), at: 7, system: system, monitors: monitors), self.window)
        }
        self.selector = .init()
        for time in 0...1 { XCTAssertNil(self.source([Fixture.sharingBar()], at: Double(time), system: 28)) }
        XCTAssertEqual(self.source([Fixture.sharingBar()], at: 2, system: 28), Fixture.browserScreen)
    }

    private func marked() -> [MeetingVideoListedWindow] { [Fixture.sharedRow(Self.area), Fixture.mark(at: Self.area)] }

    private func moved(_ window: MeetingVideoListedWindow, layer: Int? = nil, frame: CGRect? = nil) -> MeetingVideoListedWindow {
        .init(window: window.window, layer: layer ?? window.layer, frame: frame ?? window.frame, title: window.title, isOnScreen: true)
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
