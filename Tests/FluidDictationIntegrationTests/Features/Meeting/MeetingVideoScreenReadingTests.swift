import AppKit
@testable import FluidVoice_Debug
import XCTest

@MainActor
final class MeetingVideoScreenReadingTests: XCTestCase {
    private let area = CGRect(x: -300, y: 80, width: 1000, height: 700)

    func testACompleteRowIsRead() {
        let expected = MeetingVideoListedWindow(
            window: .init(windowID: 7, processID: 42, bundleIdentifier: "com.example.notes"),
            layer: 3,
            frame: self.area,
            title: "Notes",
            isOnScreen: true
        )
        XCTAssertEqual(self.windows([self.row()]), [expected])
    }

    func testARowWithoutWhatTheChoiceNeedsIsLeftOut() {
        let required = [kCGWindowNumber, kCGWindowOwnerPID, kCGWindowLayer, kCGWindowBounds].map { $0 as String }
        for key in required {
            XCTAssertEqual(self.windows([self.row(without: key), self.row(8)]).map(\.window.windowID), [8], key)
            var broken = self.row()
            broken[key] = "text"
            XCTAssertEqual(self.windows([broken, self.row(8)]).map(\.window.windowID), [8], key)
        }
        var broken = self.row()
        broken[kCGWindowBounds as String] = ["X": 1, "Y": 2]
        XCTAssertEqual(self.windows([broken]), [])
    }

    func testAMissingTitleFlagOrProgramKeepsTheRow() {
        let untitled = self.windows([self.row(without: kCGWindowName as String)])
        XCTAssertEqual(untitled.count, 1)
        XCTAssertNil(untitled.first?.title)
        XCTAssertEqual(self.windows([self.row(without: kCGWindowIsOnscreen as String)]).map(\.isOnScreen), [false])
        let unknown = MeetingVideoScreenReading.windows(in: [self.row()]) { _ in nil }
        XCTAssertEqual(unknown.map(\.window.bundleIdentifier), [""])
    }

    func testEachProgramIsLookedUpOnce() {
        for bundle in ["com.example.notes", nil] {
            var asked: [Int32] = []
            let rows = [self.row(), self.row(8), self.row(9, processID: 43), self.row(10)]
            _ = MeetingVideoScreenReading.windows(in: rows) { asked.append($0); return bundle }
            XCTAssertEqual(asked, [42, 43])
        }
    }

    func testOnlyTheSameWindowOfTheSameProcessIsOnScreen() {
        let window = MeetingVideoWindow(windowID: 7, processID: 42, bundleIdentifier: "")
        let answers: [([[String: Any]], Bool)] = [
            ([self.row()], true),
            ([], false),
            ([self.row(8)], false),
            ([self.row(processID: 43)], false),
            ([self.row(without: kCGWindowIsOnscreen as String)], false),
        ]
        for (rows, isOnScreen) in answers { XCTAssertEqual(MeetingVideoScreenReading.isOnScreen(window, in: rows), isOnScreen, "\(rows)") }
    }

    func testTheSystemTellsAShownWindowFromAHiddenOne() throws {
        let area = NSRect(x: 40, y: 40, width: 40, height: 40)
        let shown = NSWindow(contentRect: area, styleMask: [.borderless], backing: .buffered, defer: false)
        let hidden = NSWindow(contentRect: area, styleMask: [.borderless], backing: .buffered, defer: false)
        defer { [shown, hidden].forEach { $0.close() } }
        for window in [shown, hidden] {
            window.isReleasedWhenClosed = false
            window.alphaValue = 0.01
        }
        shown.orderFrontRegardless()
        CATransaction.flush()
        let (visible, invisible) = try (self.identity(shown), self.identity(hidden))
        XCTAssertEqual(MeetingVideoScreenReading.isOnScreen(visible), true)
        XCTAssertEqual(MeetingVideoScreenReading.isOnScreen(invisible), false)
        XCTAssertEqual(MeetingVideoWindowSources.windowExists(invisible), true)
        let listed = try XCTUnwrap(MeetingVideoScreenReading.windows())
        let row = try XCTUnwrap(listed.first { $0.window == visible })
        XCTAssertEqual(row.frame.size, area.size)
        XCTAssertTrue(row.isOnScreen)
        XCTAssertFalse(listed.contains { $0.window == invisible })
    }

    func testMonitorsHaveTheirPlaceAmongTheWindows() throws {
        let main = CGMainDisplayID()
        let monitors = try XCTUnwrap(MeetingVideoScreenReading.monitors())
        XCTAssertEqual(monitors.first { $0.displayID == main }?.frame, CGDisplayBounds(main))
        XCTAssertEqual(Set(monitors.map(\.displayID)).count, monitors.count)
    }

    private func identity(_ window: NSWindow) throws -> MeetingVideoWindow {
        try .init(
            windowID: XCTUnwrap(UInt32(exactly: window.windowNumber)),
            processID: ProcessInfo.processInfo.processIdentifier,
            bundleIdentifier: XCTUnwrap(Bundle.main.bundleIdentifier)
        )
    }

    private func windows(_ rows: [[String: Any]]) -> [MeetingVideoListedWindow] {
        MeetingVideoScreenReading.windows(in: rows) { _ in "com.example.notes" }
    }

    private func row(_ windowID: Int = 7, processID: Int = 42, without key: String? = nil) -> [String: Any] {
        var row: [String: Any] = [
            kCGWindowNumber as String: windowID,
            kCGWindowOwnerPID as String: processID,
            kCGWindowLayer as String: 3,
            kCGWindowBounds as String: self.area.dictionaryRepresentation,
            kCGWindowName as String: "Notes",
            kCGWindowIsOnscreen as String: true,
        ]
        if let key { row[key] = nil }
        return row
    }
}
