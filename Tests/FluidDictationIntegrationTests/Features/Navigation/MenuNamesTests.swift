@testable import FluidVoice_Debug
import AppKit
import SwiftUI
import XCTest

/// Pichi: most menus of the app show only a symbol or the chosen value, so their name is for assistive apps alone.
/// Whichever way the system draws a menu, such an app has to find it by its name and open it.
@MainActor
final class MenuNamesTests: XCTestCase {
    private struct Menus: View {
        var body: some View {
            VStack(spacing: 24) {
                Menu { Button("One") {} } label: { Image(systemName: "ellipsis") }
                    .fluidGlassMenuAction()
                    .accessibilityLabel("Action menu")
                Menu { Button("One") {} } label: { Label("Save", systemImage: "square.and.arrow.up") }
                    .fluidGlassMenuAction()
                Menu { Button("One") {} } label: { Image(systemName: "ellipsis") }
                    .menuIndicator(.hidden)
                    .meetingGlassAction(circular: true)
                    .accessibilityLabel("Round menu")
                Menu { Button("One") {} } label: { Image(systemName: "ellipsis").accessibilityLabel("Row menu").frame(width: 24, height: 24) }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                FluidDropdownPicker("Drop-down", selectedTitle: "Second", selection: .constant(2)) {
                    Text("First").tag(1)
                    Text("Second").tag(2)
                }
                .fluidDropdownStyle()
            }
            .frame(width: 400, height: 500)
        }
    }

    /// What macOS 27 tells about a menu, also on a Mac with an earlier system.
    private final class MenuOfMacOS27: NSObject {
        @objc func accessibilityRole() -> String { "AXMenuButton" }
        @objc func accessibilityTitle() -> Any { NSAttributedString(string: "Export", attributes: [.font: NSFont.systemFont(ofSize: 13)]) }
        @objc func accessibilityValue() -> Any { "Second" }
    }

    func testANameThatComesWithItsFontIsRead() {
        let menu = MenuOfMacOS27()
        XCTAssertEqual(AccessibilityTree.menus(under: menu).map(\.name), ["Export"])
        XCTAssertEqual(AccessibilityTree.elements(labelled: "Export", under: menu), [menu])
        XCTAssertEqual(AccessibilityTree.texts(under: menu), ["Export", "Second"])
        XCTAssertTrue(AccessibilityTree.describe(menu).hasSuffix("Role=AXMenuButton Title=Export Value=Second"))
    }

    func testEveryKindOfMenuTellsItsNameAndOpens() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let host = PichiMeetingUIHost(Menus().appTheme(.light), size: NSSize(width: 400, height: 500))
        defer { host.close() }
        let names = ["Action menu", "Save", "Round menu", "Row menu", "Drop-down"]
        await host.settle(timeout: 3) { AccessibilityTree.menus(under: host.view).count == names.count }
        let menus = AccessibilityTree.menus(under: host.view)
        XCTAssertEqual(menus.map(\.name), names, AccessibilityTree.describe(host.view))
        XCTAssertEqual(AccessibilityTree.texts(under: host.view), Set(names + ["Second"]), "A menu tells its name and the chosen value, nothing else")
        for (name, menu) in menus {
            let place = host.window.convertFromScreen(AccessibilityTree.frame(of: menu))
            let items = host.chooseFromMenu(at: NSPoint(x: place.midX, y: place.midY))
            XCTAssertEqual(items, name == "Drop-down" ? ["Drop-down", "First", "Second"] : ["One"], name)
        }
    }
}
