import AppKit
@testable import FluidVoice_Debug
import SwiftUI
import XCTest

/// Pichi: the Command Mode page and the notch share one conversation output. A page rendered ahead of
/// navigation leaves the output to the notch, takes it once presented, and returns it when it goes away.
/// The composer, with its attachment control and the reason it is blocked, renders all along.
@MainActor
final class PichiCommandModePageTests: XCTestCase {
    private func settle(_ view: NSView, timeout: TimeInterval = 2, until condition: () -> Bool = { false }) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            view.layoutSubtreeIfNeeded()
            view.displayIfNeeded()
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func all<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        var found: [T] = []
        func walk(_ view: NSView) {
            if let match = view as? T { found.append(match) }
            view.subviews.forEach(walk)
        }
        walk(view)
        return found
    }

    private func host(_ page: some View, theme: AppTheme) -> (NSWindow, NSHostingView<AnyView>) {
        let size = NSSize(width: 980, height: 680)
        let host = NSHostingView(rootView: AnyView(page.frame(width: size.width, height: size.height).appTheme(theme)))
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -10_000, y: -10_000), size: size),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        return (window, host)
    }

    private func close(_ window: NSWindow) {
        window.orderOut(nil)
        window.contentView = nil
        window.close()
    }

    private func composerTakesText(_ host: NSView) -> Bool {
        !self.all(NSTextView.self, in: host).filter(\.isEditable).isEmpty
            || !self.all(NSTextField.self, in: host).filter(\.isEditable).isEmpty
    }

    func testPrewarmedPageTakesTheConversationOutputOnlyWhilePresented() async throws {
        let service = CommandModeService()
        service.enableNotchOutput = true
        let prewarm = FluidPagePrewarmState()
        prewarm.begin()
        defer { if prewarm.isPrewarming { prewarm.end(presented: false) } }

        let (window, host) = self.host(
            CommandModeView(service: service, isActive: true)
                .environmentObject(AppServices.shared)
                .environment(\.fluidPagePrewarmState, prewarm),
            theme: .light
        )
        defer { self.close(window) }
        try await self.settle(host, timeout: 0.4)
        XCTAssertTrue(self.composerTakesText(host), "The composer is ready while the page is prewarmed")
        XCTAssertTrue(service.enableNotchOutput, "A page rendered ahead of navigation leaves the output to the notch")

        prewarm.end(presented: true)
        try await self.settle(host) { !service.enableNotchOutput }
        XCTAssertFalse(service.enableNotchOutput, "The presented page takes the conversation output")

        host.rootView = AnyView(EmptyView())
        try await self.settle(host) { service.enableNotchOutput }
        XCTAssertTrue(service.enableNotchOutput, "Leaving the page returns the output to the notch")
    }

    func testPageOpenedDirectlyTakesTheOutputAtOnceInDarkMode() async throws {
        let service = CommandModeService()
        service.enableNotchOutput = true
        let (window, host) = self.host(
            CommandModeView(service: service, isActive: true).environmentObject(AppServices.shared),
            theme: .dark
        )
        defer { self.close(window) }
        try await self.settle(host) { !service.enableNotchOutput }
        XCTAssertTrue(self.composerTakesText(host))
        XCTAssertFalse(service.enableNotchOutput, "Opened without prewarming, the page takes the output on appearing")

        host.rootView = AnyView(EmptyView())
        try await self.settle(host) { service.enableNotchOutput }
        XCTAssertTrue(service.enableNotchOutput)
    }

    func testSpokenCommandContinuesTheTypedDraft() {
        var drafts = CommandSessionDrafts()
        drafts.set("Look at this screenshot: ", for: "chat")
        drafts.appendSpoken("what is wrong here", for: "chat")
        XCTAssertEqual(drafts.text(for: "chat"), "Look at this screenshot: what is wrong here")
        drafts.appendSpoken("list my files", for: "empty chat")
        XCTAssertEqual(drafts.text(for: "empty chat"), "list my files")
    }
}
