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

    func testDroppedPanelIsReleasedAfterItsSelectorsReportedIt() async throws {
        let settings = SettingsStore.shared
        let previousSize = settings.overlaySize
        let controller = BottomOverlayWindowController.shared
        defer {
            controller.prepare()
            settings.overlaySize = previousSize
        }
        // Medium shows the mode, prompt and actions selectors, whose anchors report their window.
        settings.overlaySize = .medium
        controller.prepare()
        await Task.yield()
        controller.show(audioPublisher: Just(CGFloat.zero).eraseToAnyPublisher(), mode: .dictation)
        _ = await controller.hideAndWait()

        weak var panel: NSWindow?
        weak var hostingView: NSView?
        autoreleasepool {
            hostingView = controller.contentViewForTests
            panel = hostingView?.window
        }
        XCTAssertNotNil(panel, "The shown overlay must have a panel to drop")

        controller.destroyWindowForTests()
        // AppKit can hold the panel in the autorelease pool of this job until it suspends.
        try await self.eventually { panel == nil && hostingView == nil }
        XCTAssertNil(panel, "The overlay view must not keep its own panel alive")
        XCTAssertNil(hostingView, "A dropped panel must not leave its SwiftUI graph running")
    }
}
