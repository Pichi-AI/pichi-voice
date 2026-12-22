@testable import FluidVoice_Debug
import SwiftUI
import XCTest

extension XCTestCase {
    /// Runs `body` with the main window's real dictation state, without its pages and hardware observers.
    @MainActor
    func withDictationContentView(asr: ASRService, hasActiveMode: Bool = false, overlay: MenuBarManager? = nil,
                                  body: (ContentView) async throws -> Void) async throws {
        var ready: ContentView?
        let root = ContentView.dictationModeSwitchFixture(asr: asr, hasActiveMode: hasActiveMode) { ready = $0 }
            .environmentObject(overlay ?? MenuBarManager())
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
