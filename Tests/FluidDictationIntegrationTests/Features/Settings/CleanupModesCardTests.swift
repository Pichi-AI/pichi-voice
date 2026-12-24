@testable import FluidVoice_Debug
import AppKit
import SwiftUI
import XCTest

/// Pichi: the card of the cleanup styles, used with the pointer: apps and websites move between the styles through
/// their pop-ups, and a style of one's own is named, renamed and deleted. The rules behind it have their own tests.
@MainActor
final class CleanupModesCardTests: XCTestCase {
    private static let mail = CleanupMode.App(bundleID: "com.example.letters", name: "Letters")
    private var stored: PichiDefaultsSnapshot!
    private var host: PichiMeetingUIHost!

    override func setUp() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let settings = SettingsStore.shared
        self.stored = PichiDefaultsSnapshot(settings.defaults, keys: [
            SettingsStore.cleanupModesKey, SettingsStore.cleanupModeSeededAppsKey, SettingsStore.cleanupModeSeededWebsitesKey,
        ])
        settings.defaults.removeObject(forKey: SettingsStore.cleanupModesKey)
        settings.moveApp(Self.mail, toMode: "work")
        self.host = PichiMeetingUIHost(
            CleanupModesCard(settings: settings, offersStyleLevels: true, writesEmail: true, offersEmail: true, cleanupAvailable: true,
                             notice: nil, usesCleanup: {}, appsChanged: {}).padding(20),
            size: NSSize(width: 760, height: 1400)
        )
    }

    override func tearDown() async throws {
        self.host.close()
        self.stored.restore()
        SettingsStore.shared.objectWillChange.send()
    }

    private func mode(_ id: String) -> CleanupMode? {
        SettingsStore.shared.cleanupModes.first { $0.id == id }
    }

    private func apps(_ id: String) -> [String] {
        self.mode(id)?.apps.map(\.bundleID) ?? []
    }

    /// Types into the only field of the pop-up that is open and presses its button.
    private func enter(_ text: String, pressing button: String, in popUp: NSView) async throws -> Bool? {
        await self.host.settle(timeout: 2) { self.host.descendants(NSTextField.self, in: popUp).contains(where: \.isEditable) }
        guard let field = self.host.descendants(NSTextField.self, in: popUp).first(where: \.isEditable) else { return nil }
        try self.host.type(text, into: field)
        await self.host.settle(timeout: 2) { AccessibilityTree.elements(labelled: button, under: popUp).first.flatMap(AccessibilityTree.isEnabled) == true }
        guard let control = AccessibilityTree.elements(labelled: button, under: popUp).first else { return nil }
        AccessibilityTree.press(control)
        return true
    }

    func testAnAppMovesToAnotherStyleAndLeavesIt() async throws {
        try await self.host.choose("Move to Personal", inPopUpOf: Self.mail.name)
        XCTAssertEqual(self.apps("personal"), [Self.mail.bundleID])
        XCTAssertEqual(self.apps("work"), [], "An app belongs to one style")

        await self.host.press("Personal")
        try await self.host.choose("Remove from Personal", inPopUpOf: Self.mail.name)
        XCTAssertTrue(SettingsStore.shared.cleanupModes.allSatisfy { $0.apps.isEmpty }, "It follows Everything else again")
    }

    func testARunningAppIsAddedFromTheList() async throws {
        let finder = try XCTUnwrap(NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first?.localizedName)
        try await self.host.choose(finder, inPopUpOf: "Add app to Work")
        XCTAssertEqual(Set(self.apps("work")), [Self.mail.bundleID, "com.apple.finder"])
    }

    func testTheListOfAppsTellsWhichOnesFollowARuleOfTheirOwn() async throws {
        let rules = PichiKeptSettings(\.appPromptBindings)
        defer { rules.restore() }
        let finder = try XCTUnwrap(NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first?.localizedName)
        SettingsStore.shared.appPromptBindings = [.init(mode: .dictate, appBundleID: "com.apple.finder", appName: finder, promptID: nil)]
        let row = "\(finder) · Uses \(SettingsStore.DictationModeLabels.externalDefault)"
        let isListed = try await self.host.withPopUp(of: "Add app to Work", showing: row) { popUp -> Bool? in
            !AccessibilityTree.elements(labelled: row, under: popUp).isEmpty
        }
        XCTAssertEqual(isListed, true)
    }

    func testAWebsiteIsAddedByItsAddressAndMoves() async throws {
        let entered = try await self.host.withPopUp(of: "Add app to Work", showing: "Website…") { popUp -> Bool? in
            guard let row = AccessibilityTree.elements(labelled: "Website…", under: popUp).first else { return nil }
            AccessibilityTree.press(row)
            return try await self.enter("https://Letters.Example.com/inbox?box=1", pressing: "Add", in: popUp)
        }
        XCTAssertEqual(entered, true)
        XCTAssertEqual(self.mode("work")?.websites, ["letters.example.com"], "Only the address of the site is kept")

        try await self.host.choose("Move to Personal", inPopUpOf: "letters.example.com")
        XCTAssertEqual(self.mode("work")?.websites, [])
        XCTAssertEqual(self.mode("personal")?.websites, ["letters.example.com"])
        await self.host.press("Personal")
        try await self.host.choose("Remove from Personal", inPopUpOf: "letters.example.com")
        XCTAssertEqual(self.mode("personal")?.websites, [])
    }

    func testAnOwnStyleIsNamedRenamedAndDeleted() async throws {
        let added = try await self.host.withPopUp(of: "New mode", showing: "Add") { popUp in
            try await self.enter("Reports", pressing: "Add", in: popUp)
        }
        XCTAssertEqual(added, true)
        let own = try XCTUnwrap(SettingsStore.shared.cleanupModes.first { $0.kind == .custom })
        XCTAssertEqual(own.name, "Reports")
        SettingsStore.shared.moveApp(Self.mail, toMode: own.id)

        // The new style is the one in view: its own buttons are there.
        let renamed = try await self.host.withPopUp(of: "Rename", showing: "Rename mode") { popUp in
            try await self.enter("Weekly reports", pressing: "Rename", in: popUp)
        }
        XCTAssertEqual(renamed, true)
        XCTAssertEqual(self.mode(own.id)?.name, "Weekly reports")
        XCTAssertEqual(self.apps(own.id), [Self.mail.bundleID], "A new name keeps the apps")

        await self.host.settle(timeout: 5) { self.host.popUp == nil }
        await self.host.press("Delete")
        let presented = await self.host.presentedSheet(timeout: 5)
        let question = try XCTUnwrap(presented, "Deleting a style asks first")
        try XCTUnwrap(PichiMeetingUIHost.actionButton(in: question)).performClick(nil)
        await self.host.settle(timeout: 5) { self.mode(own.id) == nil }
        XCTAssertNil(self.mode(own.id))
        XCTAssertTrue(SettingsStore.shared.cleanupModes.allSatisfy { $0.apps.isEmpty }, "Its apps go back to Everything else")
    }
}
