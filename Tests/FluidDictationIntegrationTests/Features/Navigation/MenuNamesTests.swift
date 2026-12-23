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
                Menu { Button("One") {} } label: { Image(systemName: "ellipsis").frame(width: 24, height: 24) }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .accessibilityLabel("Row menu")
                FluidDropdownPicker("Drop-down", selectedTitle: "Second", selection: .constant(2)) {
                    Text("First").tag(1)
                    Text("Second").tag(2)
                }
                .fluidDropdownStyle()
            }
            .frame(width: 400, height: 500)
        }
    }

    func testEveryKindOfMenuTellsItsNameAndOpens() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let host = PichiMeetingUIHost(Menus().appTheme(.light), size: NSSize(width: 400, height: 500))
        defer { host.close() }
        let names = ["Action menu", "Save", "Round menu", "Row menu", "Drop-down"]
        await host.settle(timeout: 3) { AccessibilityTree.menus(under: host.view).count == names.count }
        let menus = AccessibilityTree.menus(under: host.view)
        XCTAssertEqual(menus.map(\.name), names, AccessibilityTree.describe(host.view))
        for (name, menu) in menus {
            let place = host.window.convertFromScreen(AccessibilityTree.frame(of: menu))
            let items = host.chooseFromMenu(at: NSPoint(x: place.midX, y: place.midY))
            XCTAssertEqual(items, name == "Drop-down" ? ["Drop-down", "First", "Second"] : ["One"], name)
        }
    }

    // TEMPORARY: which way of naming a menu reaches assistive apps on this macOS.
    func testWaysToNameAMenu() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let ways = VStack(spacing: 10) { Group {
            Menu { Button("One") {} } label: { Image(systemName: "ellipsis") }.menuStyle(.button).buttonStyle(.plain)
                .accessibilityLabel("Way 1")
            Menu { Button("One") {} } label: { Image(systemName: "ellipsis").accessibilityLabel("Way 2") }.menuStyle(.button).buttonStyle(.plain)
            Menu { Button("One") {} } label: { Label("Way 3", systemImage: "ellipsis").labelStyle(.iconOnly) }.menuStyle(.button).buttonStyle(.plain)
            Menu { Button("One") {} } label: { Image(systemName: "ellipsis").accessibilityHidden(true) }.menuStyle(.button).buttonStyle(.plain)
                .accessibilityLabel("Way 4")
            Menu { Button("One") {} } label: { Image(systemName: "ellipsis") }.menuStyle(.button).buttonStyle(.plain)
                .accessibilityElement(children: .ignore).accessibilityLabel("Way 5")
            Menu { Button("One") {} } label: { Image(systemName: "ellipsis") }.menuStyle(.button).buttonStyle(.plain)
                .accessibilityElement(children: .combine).accessibilityLabel("Way 6")
            Menu { Button("One") {} } label: { Image(systemName: "ellipsis") }.menuStyle(.button).buttonStyle(.plain)
                .accessibilityElement(children: .contain).accessibilityLabel("Way 7")
            Menu { Button("One") {} } label: { Image(systemName: "ellipsis") }.menuStyle(.borderlessButton)
                .accessibilityLabel("Way 8")
            Menu { Button("One") {} } label: { Image(systemName: "ellipsis").accessibilityLabel("Way 9") }.menuStyle(.borderlessButton)
            Menu { Button("One") {} } label: { Text("Chosen") }.menuStyle(.button).buttonStyle(.plain)
                .accessibilityLabel("Way 10").accessibilityValue("Chosen").accessibilityIdentifier("way-10")
            Menu { Button("One") {} } label: { Text("Chosen").accessibilityLabel("Way 11").accessibilityValue("Chosen") }
                .menuStyle(.button).buttonStyle(.plain)
            }; Group {
            Menu { Button("One") {} } label: {
                HStack { Image(systemName: "ellipsis"); Text("Shown") }.accessibilityElement(children: .ignore).accessibilityLabel("Way 15")
            }.menuStyle(.button).buttonStyle(.plain)
            Menu("Way 16", systemImage: "ellipsis") { Button("One") {} }.labelStyle(.iconOnly).menuStyle(.button).buttonStyle(.plain)
            Menu { Button("One") {} } label: { Image(systemName: "ellipsis") }.menuStyle(.button).buttonStyle(.plain)
                .accessibilityRepresentation { Button("Way 17") {} }
            Menu { Button("One") {} } label: { Image(systemName: "ellipsis") }.menuStyle(.button).buttonStyle(.plain).help("Way 18")
            Picker("Way 12", selection: .constant(1)) { Text("Chosen").tag(1); Text("Other").tag(2) }.pickerStyle(.menu)
            Menu("Way 13") { Button("One") {} }
            Button("Way 14") {}.buttonStyle(.plain).accessibilityLabel("Way 14 named")
        } }
        let host = PichiMeetingUIHost(ways.frame(width: 400, height: 900), size: NSSize(width: 400, height: 900))
        defer { host.close() }
        await host.settle(timeout: 1)
        for _ in 0..<10 { try await Task.sleep(for: .milliseconds(50)) }
        print("WAYS TREE\n\(AccessibilityTree.describe(host.view))\nWAYS VIEWS\n\(host.dump())\nWAYS END")
    }
}
