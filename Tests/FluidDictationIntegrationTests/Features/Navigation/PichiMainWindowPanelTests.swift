@testable import FluidVoice_Debug
import AppKit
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
}
