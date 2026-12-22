import AppKit
@testable import FluidVoice_Debug
import SwiftUI
import XCTest

/// Pichi: the main window's content panel draws its hairline border inside the panel, so the page keeps
/// exactly the window margin around it in both appearances.
@MainActor
final class PichiMainWindowPanelTests: XCTestCase {
    func testContentPanelKeepsTheWindowMarginAroundThePageInBothAppearances() {
        for (theme, scheme) in [(AppTheme.light, ColorScheme.light), (AppTheme.dark, ColorScheme.dark)] {
            let panel = Color.clear
                .frame(width: 300, height: 200)
                .mainWindowContentPanel()
                .environment(\.colorScheme, scheme)
                .appTheme(theme)
            let size = NSHostingController(rootView: panel).sizeThatFits(in: NSSize(width: 1_000, height: 1_000))
            XCTAssertEqual(size.width, 300 + 2 * MainWindowChrome.margin, accuracy: 0.5, "\(scheme)")
            XCTAssertEqual(size.height, 200 + 2 * MainWindowChrome.margin, accuracy: 0.5, "\(scheme)")
        }
    }

    /// One color runs from the sidebar through the title bar, and a drag inside the page never moves the window.
    func testWindowChromeContinuesTheSidebarColorThroughTheTitleBar() async {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let chrome = MainWindowChromeConfiguratorView()
        window.contentView?.addSubview(chrome)
        chrome.enabled = true
        for theme in [AppTheme.light, AppTheme.dark] {
            let color = NSColor(theme.palette.sidebarBackground)
            chrome.chromeColor = color
            await self.nextMainQueueTurn()
            XCTAssertEqual(window.backgroundColor, color)
            XCTAssertTrue(window.isOpaque)
            XCTAssertTrue(window.titlebarAppearsTransparent)
            XCTAssertTrue(window.styleMask.contains(.fullSizeContentView))
            XCTAssertFalse(window.isMovableByWindowBackground)
        }

        chrome.enabled = false
        await self.nextMainQueueTurn()
        XCTAssertEqual(window.backgroundColor, .windowBackgroundColor)
        XCTAssertFalse(window.titlebarAppearsTransparent)
        XCTAssertFalse(window.styleMask.contains(.fullSizeContentView))
    }

    /// The configurator applies its changes on the next turn of the main queue.
    private func nextMainQueueTurn() async {
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    }
}
