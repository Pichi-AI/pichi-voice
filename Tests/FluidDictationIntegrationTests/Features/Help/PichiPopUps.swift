@testable import FluidVoice_Debug
import AppKit
import XCTest

/// The app's pop-ups in a test. Each is a window of its own over the page's window, and it closes on a click anywhere
/// else, also in another app: someone who uses this Mac during a run closes it. So a row that is gone is opened again.
@MainActor
extension PichiMeetingUIHost {
    var popUp: NSView? {
        self.window.childWindows?.last?.contentView
    }

    /// The window the page opened over itself: a sheet, or a pop-up window of the app.
    func openedWindow(timeout: TimeInterval = 5) async -> NSWindow? {
        await self.settle(timeout: timeout) { (self.window.attachedSheet ?? self.window.childWindows?.last) != nil }
        return self.window.attachedSheet ?? self.window.childWindows?.last
    }

    /// Presses the button with this name once it is on the page.
    @discardableResult
    func press(_ name: String, file: StaticString = #filePath, line: UInt = #line) async -> Bool {
        await self.settle(timeout: 5) { !AccessibilityTree.elements(labelled: name, under: self.view).isEmpty }
        guard let button = AccessibilityTree.elements(labelled: name, under: self.view).first else {
            XCTFail("The page has no \(name)", file: file, line: line)
            return false
        }
        AccessibilityTree.press(button)
        return true
    }

    /// Opens the pop-up behind the button with this name and gives it to `use` once it shows `expected`.
    @discardableResult
    func withPopUp<Result>(of button: String, showing expected: String, file: StaticString = #filePath, line: UInt = #line,
                           _ use: (NSView) async throws -> Result?) async throws -> Result? {
        for _ in 0..<3 {
            if self.popUp == nil, await !self.press(button, file: file, line: line) { return nil }
            await self.settle(timeout: 3) { self.popUpShows(expected) }
            if let popUp = self.popUp, self.popUpShows(expected), let result = try await use(popUp) { return result }
        }
        XCTFail("The pop-up of \(button) does not show \(expected): \(self.popUp.map { AccessibilityTree.texts(under: $0).sorted() } ?? [])", file: file, line: line)
        return nil
    }

    /// Opens the pop-up behind a button and presses one of its rows.
    @discardableResult
    func choose(_ row: String, inPopUpOf button: String, file: StaticString = #filePath, line: UInt = #line) async throws -> Bool {
        try await self.withPopUp(of: button, showing: row, file: file, line: line) { popUp in
            guard let item = AccessibilityTree.elements(labelled: row, under: popUp).first else { return nil }
            AccessibilityTree.press(item)
            return true
        } ?? false
    }

    private func popUpShows(_ text: String) -> Bool {
        self.popUp.map { AccessibilityTree.texts(under: $0).contains(text) } ?? false
    }
}
