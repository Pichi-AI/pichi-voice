@testable import FluidVoice_Debug
import XCTest

final class MeetingVideoShareSelectorTests: XCTestCase {
    private let callWindow = MeetingCallWindow(windowID: 8382, processID: 42, bundleIdentifier: "com.example.calls")
    private let sharedWindow = MeetingCallWindow(windowID: 8099, processID: 77, bundleIdentifier: "com.example.notes")
    private let frameTitle = "Sharing frame"
    private let main = MeetingVideoMonitor(displayID: 1, frame: CGRect(x: 0, y: 0, width: 1920, height: 1080))
    private let left = MeetingVideoMonitor(displayID: 2, frame: CGRect(x: -1440, y: -200, width: 1440, height: 900))
    private let windowArea = CGRect(x: 306, y: 83, width: 1086, height: 750)

    func testAFrameAroundTheMonitorRecordsTheMonitor() {
        XCTAssertEqual(self.source([self.frame(self.main.frame)]), self.display(1))
    }

    func testAFrameAroundOneForeignWindowRecordsIt() {
        XCTAssertEqual(self.source([self.frame(self.windowArea), self.foreign(self.windowArea)]), .window(self.sharedWindow))
    }

    func testAWindowWinsOverTheMonitorUntilItNoLongerMatches() {
        let frame = self.frame(self.main.frame)
        let whole = self.source([frame, self.foreign(self.main.frame)])
        XCTAssertEqual(whole, .window(self.sharedWindow))
        XCTAssertEqual(self.source([frame, self.foreign(self.windowArea)], current: whole), self.display(1))
    }

    func testTheCallWindowBackOnScreenIsRecordedDespiteTheFrame() {
        let call = CGRect(x: 876, y: 46, width: 944, height: 940)
        for area in [CGRect(x: -2, y: -1, width: 1924, height: 1), self.main.frame, self.windowArea] {
            let rows = [self.frame(area), self.foreign(self.windowArea), self.own(8382, call, title: "Call")]
            XCTAssertEqual(self.source(rows, current: .window(self.sharedWindow)), .window(self.callWindow), "\(area)")
        }
        let hidden = self.own(8382, call, title: "Call", isOnScreen: false)
        XCTAssertEqual(self.source([self.frame(self.main.frame), hidden]), self.display(1))
    }

    func testNothingButTheCallWindowIsRecordedWithoutOneClearFrame() {
        let whole = self.frame(self.main.frame)
        let twin = self.foreign(self.windowArea, windowID: 8100, processID: 78)
        let doubtful: [(String, [MeetingVideoListedWindow])] = [
            ("no frame", [self.foreign(self.main.frame)]),
            ("hidden frame", [self.own(8484, self.main.frame, title: self.frameTitle, layer: 96, isOnScreen: false)]),
            ("two frames", [whole, self.own(8485, self.main.frame, title: self.frameTitle, layer: 96)]),
            ("two windows", [self.frame(self.windowArea), self.foreign(self.windowArea), twin]),
            ("part of the screen", [self.frame(self.windowArea)]),
            ("frame still being drawn", [self.frame(CGRect(x: -2, y: -1, width: 1924, height: 1))]),
            ("frame of another program", [self.foreign(self.main.frame, title: self.frameTitle, layer: 96)]),
        ]
        for (name, rows) in doubtful {
            XCTAssertEqual(self.source(rows), .window(self.callWindow), name)
        }
    }

    func testTheEndOfSharingReturnsToTheCallWindow() {
        let shared = MeetingVideoSource.window(self.sharedWindow), window = self.foreign(self.windowArea)
        let secondFrame = self.own(8485, self.windowArea, title: self.frameTitle, layer: 96)
        for rows in [[window], [window, self.frame(self.windowArea), secondFrame]] {
            XCTAssertEqual(self.source(rows, current: shared), .window(self.callWindow))
            XCTAssertEqual(self.source(rows, current: self.display(1)), .window(self.callWindow))
        }
        XCTAssertEqual(self.source([self.frame(self.windowArea)], current: self.display(1)), .window(self.callWindow))
    }

    func testAModuleWithoutAFrameTitleRecordsOnlyTheCallWindow() {
        let untitled = self.own(8484, self.main.frame, title: nil, layer: 96)
        XCTAssertEqual(self.source([untitled], frameTitle: nil), .window(self.callWindow))
    }

    func testWindowsOfTheCallProgramAndServiceWindowsAreNotChosen() {
        let frame = self.frame(self.windowArea)
        let others = [
            self.own(5673, self.windowArea, title: "Home"),
            self.own(8383, self.windowArea, title: "Floating video", layer: 26),
            self.foreign(self.windowArea, layer: 25),
            self.foreign(self.windowArea, isOnScreen: false),
        ]
        for other in others {
            XCTAssertEqual(self.source([frame, other]), .window(self.callWindow), "\(other)")
        }
        XCTAssertEqual(self.source([frame, self.foreign(self.windowArea)] + others), .window(self.sharedWindow))
    }

    func testAFrameInTheLayerOfOrdinaryWindowsLeadsToTheForeignWindow() {
        let rows = [
            self.own(8484, self.windowArea, title: self.frameTitle),
            self.own(8638, self.windowArea, title: "Chats"),
            self.own(8665, CGRect(x: 1698, y: 669, width: 192, height: 286), title: "Compact view", layer: 19),
            self.foreign(self.windowArea),
        ]
        XCTAssertEqual(self.source(rows), .window(self.sharedWindow))
        XCTAssertEqual(self.source(Array(rows.dropLast())), .window(self.callWindow))
    }

    func testTheWholeScreenIsFoundAmongTheOtherWindowsOfTheCallProgram() {
        let rows = [
            self.own(5673, CGRect(x: 395, y: 30, width: 1280, height: 956), title: "Home"),
            self.own(8383, CGRect(x: 1638, y: 50, width: 252, height: 177), title: "Floating video", layer: 26),
            self.frame(self.main.frame),
            self.own(8485, CGRect(x: 10, y: 920, width: 56, height: 56), title: "Sharing tools", layer: 96),
        ]
        XCTAssertEqual(self.source(rows), self.display(1))
    }

    func testAMovedWindowIsKeptWhileItAndTheFrameAreOnScreen() {
        let shared = MeetingVideoSource.window(self.sharedWindow)
        let frame = self.frame(self.windowArea), moved = self.windowArea.offsetBy(dx: 120, dy: 40)
        XCTAssertEqual(self.source([frame, self.foreign(moved)], current: shared), shared)
        XCTAssertEqual(self.source([frame, self.foreign(moved)]), .window(self.callWindow))
        XCTAssertEqual(self.source([self.foreign(moved)], current: shared), .window(self.callWindow))
        XCTAssertEqual(self.source([frame], current: shared), .window(self.callWindow))
        XCTAssertEqual(self.source([frame, self.foreign(moved, isOnScreen: false)], current: shared), .window(self.callWindow))
        XCTAssertEqual(self.source([frame, self.foreign(moved, processID: 78)], current: shared), .window(self.callWindow))
    }

    func testAnotherWindowInsideTheFrameReplacesTheKeptOne() {
        let next = self.foreign(self.windowArea, windowID: 8100, processID: 78)
        let rows = [self.frame(self.windowArea), self.foreign(self.windowArea.offsetBy(dx: 120, dy: 40)), next]
        XCTAssertEqual(self.source(rows, current: .window(self.sharedWindow)), .window(next.window))
    }

    func testAWindowIsKnownByItsNumberAndProcessWhateverItsBundleIdentifier() {
        let shared = MeetingVideoSource.window(self.sharedWindow), moved = self.windowArea.offsetBy(dx: 120, dy: 40)
        for bundle in ["", "com.example.unknown"] {
            let call = self.own(8382, self.windowArea, title: "Call", bundle: bundle)
            XCTAssertEqual(self.source([self.frame(self.main.frame), call]), .window(self.callWindow), bundle)
            for area in [moved, self.windowArea] {
                XCTAssertEqual(self.source([self.frame(self.windowArea), self.foreign(area, bundle: bundle)], current: shared), shared, bundle)
            }
        }
    }

    func testTwoWindowsOfTheFrameLeaveTheChoiceToTheMonitorOrTheKeptWindow() {
        let whole = [self.frame(self.main.frame), self.foreign(self.main.frame), self.foreign(self.main.frame, windowID: 8100, processID: 78)]
        XCTAssertEqual(self.source(whole), self.display(1))
        let part = [self.frame(self.windowArea), self.foreign(self.windowArea), self.foreign(self.windowArea, windowID: 8100, processID: 78)]
        XCTAssertEqual(self.source(part, current: .window(self.sharedWindow)), .window(self.sharedWindow))
        XCTAssertEqual(self.source(part, current: .window(part[2].window)), .window(part[2].window))
    }

    func testTwoMonitorsInOnePlaceAreNotChosen() {
        let twin = MeetingVideoMonitor(displayID: 3, frame: self.main.frame)
        XCTAssertEqual(self.source([self.frame(self.main.frame)], otherMonitors: [twin]), .window(self.callWindow))
    }

    func testTheSharedOneOfTwoMonitorsIsChosen() {
        XCTAssertEqual(self.source([self.frame(self.main.frame)], otherMonitors: [self.left]), self.display(1))
        XCTAssertEqual(self.source([self.frame(self.left.frame)], otherMonitors: [self.left]), self.display(2))
        XCTAssertEqual(self.source([self.frame(self.left.frame)]), .window(self.callWindow))
    }

    func testEveryEdgeMayDifferByThreePointsAndNoMore() {
        let area = self.windowArea, screen = self.main.frame
        for (distance, matches) in [(3.0, true), (-3, true), (3.5, false), (-3.5, false)] {
            let changes: [(CGRect) -> CGRect] = [
                { CGRect(x: $0.minX + distance, y: $0.minY, width: $0.width - distance, height: $0.height) },
                { CGRect(x: $0.minX, y: $0.minY + distance, width: $0.width, height: $0.height - distance) },
                { CGRect(x: $0.minX, y: $0.minY, width: $0.width + distance, height: $0.height) },
                { CGRect(x: $0.minX, y: $0.minY, width: $0.width, height: $0.height + distance) },
            ]
            for (edge, change) in changes.enumerated() {
                let window = self.source([self.frame(change(area)), self.foreign(area)])
                XCTAssertEqual(window, .window(matches ? self.sharedWindow : self.callWindow), "window \(edge) \(distance)")
                let monitor = self.source([self.frame(change(screen))])
                XCTAssertEqual(monitor, matches ? self.display(1) : .window(self.callWindow), "monitor \(edge) \(distance)")
            }
        }
    }

    func testAFrameIsEnoughWithoutACallWindow() {
        let programs = [self.program(42)], moved = self.windowArea.offsetBy(dx: 120, dy: 40)
        XCTAssertEqual(self.shared([self.frame(self.main.frame)], programs), self.display(1))
        XCTAssertEqual(self.shared([self.frame(self.windowArea), self.foreign(self.windowArea)], programs), .window(self.sharedWindow))
        let kept = self.shared([self.frame(self.windowArea), self.foreign(moved)], programs, current: .window(self.sharedWindow))
        XCTAssertEqual(kept, .window(self.sharedWindow))
        XCTAssertNil(self.shared([self.foreign(self.main.frame)], programs, current: self.display(1)))
        XCTAssertNil(self.shared([self.frame(self.windowArea)], programs))
        XCTAssertNil(self.shared([self.frame(self.main.frame)], []))
    }

    func testOnlyOneFrameOfAllProgramsOfTheCallIsFollowed() {
        let first = self.frame(self.main.frame), programs = [self.program(42), self.program(43)]
        let second = self.foreign(self.main.frame, windowID: 8485, processID: 43, title: self.frameTitle, layer: 96)
        XCTAssertEqual(self.shared([first], programs), self.display(1))
        let ofSecond = MeetingVideoDisplay(displayID: 1, callProcessID: 43, callBundleIdentifier: "com.example.calls")
        XCTAssertEqual(self.shared([second], programs), .display(ofSecond))
        XCTAssertNil(self.shared([first, second], programs))
        XCTAssertNil(self.shared([first, second], programs, current: self.display(1)))
        XCTAssertNil(self.shared([second], [self.program(42)]))
    }

    private func program(_ processID: Int32) -> MeetingVideoSharingProgram {
        .init(processID: processID, bundleIdentifier: "com.example.calls", frameTitle: self.frameTitle)
    }

    private func shared(
        _ windows: [MeetingVideoListedWindow],
        _ programs: [MeetingVideoSharingProgram],
        current: MeetingVideoSource? = nil
    ) -> MeetingVideoSource? {
        MeetingVideoShareSelector.source(callWindow: nil, programs: programs, current: current, windows: windows, monitors: [self.main])
    }

    private func source(
        _ windows: [MeetingVideoListedWindow],
        current: MeetingVideoSource? = nil,
        frameTitle: String? = "Sharing frame",
        otherMonitors: [MeetingVideoMonitor] = []
    ) -> MeetingVideoSource {
        MeetingVideoShareSelector.source(
            callWindow: self.callWindow,
            programs: frameTitle.map { [.init(processID: 42, bundleIdentifier: "com.example.calls", frameTitle: $0)] } ?? [],
            current: current,
            windows: windows,
            monitors: [self.main] + otherMonitors
        ) ?? .window(self.callWindow)
    }

    private func display(_ id: UInt32) -> MeetingVideoSource {
        .display(.init(displayID: id, callProcessID: 42, callBundleIdentifier: "com.example.calls"))
    }

    private func frame(_ area: CGRect) -> MeetingVideoListedWindow {
        self.own(8484, area, title: self.frameTitle, layer: 96)
    }

    private func own(
        _ id: UInt32,
        _ area: CGRect,
        title: String?,
        layer: Int = 0,
        isOnScreen: Bool = true,
        bundle: String = "com.example.calls"
    ) -> MeetingVideoListedWindow {
        let window = MeetingCallWindow(windowID: id, processID: 42, bundleIdentifier: bundle)
        return .init(window: window, layer: layer, frame: area, title: title, isOnScreen: isOnScreen)
    }

    private func foreign(
        _ area: CGRect,
        windowID: UInt32 = 8099,
        processID: Int32 = 77,
        title: String? = "Notes",
        layer: Int = 0,
        isOnScreen: Bool = true,
        bundle: String = "com.example.notes"
    ) -> MeetingVideoListedWindow {
        let window = MeetingCallWindow(windowID: windowID, processID: processID, bundleIdentifier: bundle)
        return .init(window: window, layer: layer, frame: area, title: title, isOnScreen: isOnScreen)
    }
}
