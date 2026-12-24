@testable import FluidVoice_Debug
import AppKit
import Carbon.HIToolbox
import SwiftUI
import XCTest

/// Pichi: the parent's shared controls take plain English literals. They translate the words a screen owns and leave
/// names alone, so an app or a mode somebody called "History" keeps its name in the Russian interface.
@MainActor
final class PichiSharedControlsCopyTests: XCTestCase {
    override func setUp() async throws { PichiHostedAccessibility.turnOn(for: self) }

    func testControlsTranslateTheirOwnWordsAndLeaveNamesAlone() async throws {
        let texts = try await self.russianTexts {
            FluidSettingsGroup(title: "Shortcuts", hint: "Privacy") {
                FluidSettingsRow(title: "Dictation") { EmptyView() }
                FluidSettingsRow(title: "Settings", isUserTitle: true) { EmptyView() }
            }
            FluidMenuItem(title: "Overlay", systemImage: "app") {}
            FluidMenuItem(title: "History", isUserTitle: true, systemImage: "app") {}
            BrandCopyText("Make FluidVoice better.")
            BrandCopyText(userData: "Ask FluidVoice")
        }
        for shown in ["Сочетания клавиш", "Приватность", "Диктовка", "Settings", "Индикатор", "History", "Ask FluidVoice"] {
            XCTAssertTrue(texts.contains(shown), "\(shown) is missing in \(texts)")
        }
        for wrong in ["Настройки", "История"] {
            XCTAssertFalse(texts.contains(wrong), "The name was translated to \(wrong)")
        }
        XCTAssertTrue(texts.contains("Помогите улучшить \(AppBrand.appName)."), "\(texts)")
    }

    func testBuiltInModesAreTranslatedAndTheUsersOwnNameIsNot() {
        func mode(_ kind: CleanupMode.Kind, _ name: String) -> CleanupMode {
            CleanupMode(id: name, kind: kind, name: name, level: .none, style: .formal, apps: [])
        }
        PichiInterfaceLanguageOverride.run(.russian) {
            XCTAssertEqual(mode(.personal, "Personal").displayName, "Личное")
            XCTAssertEqual(mode(.everythingElse, "Everything else").displayName, "Всё остальное")
            XCTAssertEqual(mode(.custom, "Personal").displayName, "Personal")
        }
        PichiInterfaceLanguageOverride.run(.english) {
            XCTAssertEqual(mode(.personal, "Personal").displayName, "Personal")
        }
    }

    /// A shortcut's name arrives in the interface language, while the parent orders keycaps by their English names.
    func testKeycapsKeepTheirOrderAndSidesInRussian() {
        let chord = HotkeyShortcut(keyCode: UInt16(kVK_Space), modifierFlags: [.command, .option])
        let sides = HotkeyShortcut(keyCode: UInt16(kVK_Command), modifierFlags: [], modifierKeyCodes: [UInt16(kVK_Command), UInt16(kVK_RightOption)])
        PichiInterfaceLanguageOverride.run(.russian) {
            XCTAssertEqual(ShortcutKeycaps.localizedCaps(for: chord.displayString), ["⌥", "⌘", "пробел"], chord.displayString)
            XCTAssertEqual(ShortcutKeycaps.localizedCaps(for: sides.displayString), ["Правая ⌥", "⌘"], sides.displayString)
            XCTAssertEqual(ShortcutKeycaps.localizedCaps(for: sides.displayString, preservingModifierSides: true), ["Правая ⌥", "Левая ⌘"], sides.displayString)
            XCTAssertEqual(ShortcutKeycaps.localizedCaps(for: "`"), ["Обр. кавычка"])
        }
        PichiInterfaceLanguageOverride.run(.english) {
            XCTAssertEqual(ShortcutKeycaps.localizedCaps(for: chord.displayString), ["⌥", "⌘", "space"], chord.displayString)
            XCTAssertEqual(ShortcutKeycaps.localizedCaps(for: sides.displayString), ["Right ⌥", "⌘"], sides.displayString)
        }
    }

    private func russianTexts(@ViewBuilder _ content: () -> some View) async throws -> Set<String> {
        try await PichiInterfaceLanguageOverride.run(.russian) {
            let size = NSSize(width: 600, height: 600)
            let view = NSHostingView(rootView: AnyView(
                VStack { content() }
                    .frame(width: size.width, height: size.height)
                    .appTheme(.light)
                    .environment(\.locale, PichiInterfaceLanguage.russian.locale)
            ))
            view.frame = NSRect(origin: .zero, size: size)
            let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -10_000, y: -10_000), size: size),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = view
            window.orderFrontRegardless()
            defer {
                window.contentView = nil
                window.close()
            }
            let deadline = Date().addingTimeInterval(3)
            var texts: Set<String> = []
            repeat {
                view.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(50))
                texts = AccessibilityTree.texts(under: view)
            } while Date() < deadline && !texts.contains("Диктовка")
            return texts
        }
    }
}
