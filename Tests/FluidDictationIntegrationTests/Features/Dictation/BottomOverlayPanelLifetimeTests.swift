import AppKit
import Combine
@testable import FluidVoice_Debug
import XCTest

/// The bottom overlay panel hosts `BottomOverlayView`, so the view must not own the panel.
/// Its selector anchors used to keep the panel strongly in view state. A panel the
/// controller let go of then stayed alive with a running SwiftUI graph, and a later
/// update of that graph freed the panel and its hosting view mid-update, which crashed
/// the test host in whole-suite runs.
@MainActor
final class BottomOverlayPanelLifetimeTests: XCTestCase {
    /// Waits up to five seconds; the assertions that follow report a timeout.
    private func eventually(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    /// Runs the main run loop until `condition` holds, for up to five seconds, and returns
    /// whether it held. Each turn runs in its own autorelease pool, as each event of the app's
    /// own loop does. While an async test is suspended, AppKit and SwiftUI run loop callouts
    /// can autorelease objects into a pool that XCTest drains only after the test returns, so
    /// a release check there can fail although nothing owns the object any more.
    @discardableResult
    private func runMainLoop(until condition: () -> Bool) -> Bool {
        let deadline = Date(timeIntervalSinceNow: 5)
        while !autoreleasepool(invoking: condition) {
            guard Date() < deadline else { return false }
            autoreleasepool { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.005)) }
        }
        return true
    }

    /// The views that report each selector's frame and window, from left to right.
    private static func selectorAnchors(in root: NSView) -> [NSView] {
        var anchors: [NSView] = []
        var views = [root]
        while let view = views.popLast() {
            if String(describing: type(of: view)) == "AnchorReportingView" {
                anchors.append(view)
            }
            views.append(contentsOf: view.subviews)
        }
        return anchors.sorted { $0.convert($0.bounds, to: nil).minX < $1.convert($1.bounds, to: nil).minX }
    }

    /// Clicks the middle of a view through its window, the way AppKit delivers a mouse click.
    private static func click(_ view: NSView) throws {
        let window = try XCTUnwrap(view.window)
        let frame = view.convert(view.bounds, to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type,
                location: NSPoint(x: frame.midX, y: frame.midY),
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 0,
                clickCount: 1,
                pressure: type == .leftMouseDown ? 1 : 0
            ))
            window.sendEvent(event)
        }
    }

    /// The view keeps the panel weakly, yet a tap on a selector must still hand the shown
    /// panel to that selector's menu: without a parent window the menu does not open.
    func testSelectorTapsOpenTheirMenusOnTheShownPanel() async throws {
        let settings = SettingsStore.shared
        let previousSize = settings.overlaySize
        let controller = BottomOverlayWindowController.shared
        let promptMenu = BottomOverlayPromptMenuController.shared
        let actionsMenu = BottomOverlayActionsMenuController.shared
        defer {
            promptMenu.hide()
            actionsMenu.hide()
            controller.hideImmediately()
            settings.overlaySize = previousSize
        }
        // Medium shows the prompt selector and the actions button side by side.
        settings.overlaySize = .medium
        controller.prepare()
        await Task.yield()
        controller.show(audioPublisher: Just(CGFloat.zero).eraseToAnyPublisher(), mode: .dictation)
        let hostingView = try XCTUnwrap(controller.contentViewForTests)
        let panel = try XCTUnwrap(hostingView.window)

        var anchors: [NSView] = []
        try await self.eventually {
            anchors = Self.selectorAnchors(in: hostingView).filter { $0.window === panel && !$0.bounds.isEmpty }
            return anchors.count == 2
        }
        XCTAssertEqual(anchors.count, 2, "The medium overlay must lay out the prompt selector and the actions button")
        guard anchors.count == 2 else { return }
        // An anchor reports again whenever its frame or window changed, so after a layout
        // pass the frame and window it last reported to the view are the current ones.
        anchors.forEach { $0.needsLayout = true }
        panel.layoutIfNeeded()
        await Task.yield()

        try Self.click(anchors[0])
        try await self.eventually { promptMenu.isMenuVisible }
        XCTAssertTrue(promptMenu.isMenuVisible, "A tap on the prompt selector must open the prompt menu")
        let promptMenuWindow = panel.childWindows?.first { $0.isVisible }
        XCTAssertNotNil(promptMenuWindow, "The prompt menu must open as a child window of the shown panel")

        try Self.click(anchors[1])
        let actionsMenuWindow: () -> NSWindow? = {
            panel.childWindows?.first { $0.isVisible && $0 !== promptMenuWindow }
        }
        try await self.eventually { !promptMenu.isMenuVisible && actionsMenuWindow() != nil }
        XCTAssertFalse(promptMenu.isMenuVisible, "A tap on the actions button must close the prompt menu")
        XCTAssertNotNil(actionsMenuWindow(), "The actions menu must open as a child window of the shown panel")

        promptMenu.hide()
        actionsMenu.hide()
        _ = await controller.hideAndWait()
    }

    /// Synchronous on purpose: the overlay is shown, hidden and dropped inside autorelease
    /// pools that the test drains, so the release check does not depend on a pool outside it.
    func testDroppedPanelIsReleasedAfterItsSelectorsReportedIt() {
        let settings = SettingsStore.shared
        let previousSize = settings.overlaySize
        let controller = BottomOverlayWindowController.shared
        defer {
            controller.prepare()
            settings.overlaySize = previousSize
        }
        weak var panel: NSWindow?
        weak var hostingView: NSView?
        autoreleasepool {
            // Medium shows the prompt selector and the actions button, whose anchors report their window.
            settings.overlaySize = .medium
            controller.prepare()
        }
        // One pass of the run loop, so work queued by the size change runs before the show.
        autoreleasepool { _ = RunLoop.main.run(mode: .default, before: Date()) }
        autoreleasepool {
            controller.show(audioPublisher: Just(CGFloat.zero).eraseToAnyPublisher(), mode: .dictation)
            hostingView = controller.contentViewForTests
            panel = hostingView?.window
        }
        XCTAssertNotNil(panel, "The shown overlay must have a panel to drop")
        let reported = self.runMainLoop {
            guard let hostingView, let panel else { return false }
            return Self.selectorAnchors(in: hostingView).filter { $0.window === panel && !$0.bounds.isEmpty }.count == 2
        }
        XCTAssertTrue(reported, "The selectors must report the shown panel before it is dropped")

        // Hide as a finished dictation does, until the hide has ended the presentation.
        let hidden = self.expectation(description: "The overlay hides")
        Task {
            _ = await controller.hideAndWait()
            hidden.fulfill()
        }
        autoreleasepool { self.wait(for: [hidden], timeout: 5) }
        let ended = self.runMainLoop { !NotchContentState.shared.isBottomOverlayPresented }
        XCTAssertTrue(ended, "The hide must end the presentation")

        autoreleasepool { controller.destroyWindowForTests() }
        self.runMainLoop { panel == nil && hostingView == nil }
        XCTAssertNil(panel, "The overlay view must not keep its own panel alive")
        XCTAssertNil(hostingView, "A dropped panel must not leave its SwiftUI graph running")
    }
}
