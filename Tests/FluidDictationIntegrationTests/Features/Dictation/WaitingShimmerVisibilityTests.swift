import AppKit
@testable import FluidVoice_Debug
import XCTest

/// Pichi: the waiting shimmer runs without end, so it must also stop in a window that macOS no longer shows,
/// for example behind another one, and go on when the window is seen again.
@MainActor
final class WaitingShimmerVisibilityTests: XCTestCase {
    func testTheShimmerStopsWhileItsWindowIsCoveredAndGoesOnAfterwards() async throws {
        let view = CompositorShimmerSweepView(frame: CGRect(x: 0, y: 0, width: 100, height: 20))
        // A test host's window may never reach the screen, so the test says whether macOS shows it.
        var isOnScreen = true
        view.isWindowOnScreen = { _ in isOnScreen }
        let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.contentView = view
        window.orderFrontRegardless()
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        try await Task.sleep(for: .milliseconds(50))
        let gradient = try XCTUnwrap(view.layer?.sublayers?.first)
        func isMoving() -> Bool { gradient.animation(forKey: "fluid.shimmer.locations") != nil }
        XCTAssertTrue(isMoving())

        for shown in [false, true] {
            isOnScreen = shown
            NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
            XCTAssertEqual(isMoving(), shown, shown ? "A window seen again shows the shimmer" : "A covered window must stop the shimmer")
        }

        // Another window's change says nothing about this one.
        isOnScreen = false
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: NSWindow())
        XCTAssertTrue(isMoving())
    }
}
