import Combine
@testable import FluidVoice_Debug
import SwiftUI
import XCTest

/// Pichi: the dictation key pressed while a meeting, a file or the Local API uses the microphone or the model
/// says so even when the main window is closed. The menu bar opens the window on `audioCaptureFailurePresented`.
@MainActor
final class DictationBlockedNoticeTests: XCTestCase {
    func testDictationKeyRefusedByAMeetingReachesTheClosedWindow() async throws {
        let asr = ASRService()
        let lease = try asr.acquireExclusiveActivity(.meeting)
        defer { asr.releaseExclusiveActivity(lease) }
        var notices = 0
        let subscription = asr.audioCaptureFailurePresented.sink { notices += 1 }
        defer { subscription.cancel() }

        try await self.withContentView(asr: asr) { view in
            await view.beginDictationModeSwitchForTesting()?.value
        }

        XCTAssertEqual(notices, 1, "Without the notice the key press looks dead")
        XCTAssertTrue(asr.showError)
        XCTAssertEqual(asr.errorMessage, ASRActivityError.activityInProgress(.meeting).localizedDescription)
        XCTAssertFalse(asr.isRunningOrStarting)
        asr.showError = false
    }

    private func withContentView(asr: ASRService, body: (ContentView) async throws -> Void) async throws {
        var ready: ContentView?
        let root = ContentView.dictationModeSwitchFixture(asr: asr, hasActiveMode: false) { ready = $0 }
            .environmentObject(MenuBarManager())
        let host = NSHostingView(rootView: root)
        host.frame = NSRect(x: 0, y: 0, width: 120, height: 80)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer {
            window.contentView = nil
            window.close()
        }
        host.layoutSubtreeIfNeeded()
        let deadline = ContinuousClock.now + .seconds(3)
        while ready == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try await body(XCTUnwrap(ready, "SwiftUI must install the real ContentView state"))
    }
}
