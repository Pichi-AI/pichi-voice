@testable import FluidVoice_Debug
import AppKit
import SwiftUI
import XCTest

/// Pichi: a drop-down has its options only while it is open, so the texts of a page say nothing about them. Here the
/// drop-downs of a page are opened in the Russian interface one after another, as a click does. Nothing is chosen: a
/// choice would play a sound or change the output device of this Mac.
extension PichiRussianPagesTests {
    func testSettingsMenusHaveNoEnglishText() async throws {
        let settings = SettingsStore.shared
        let earlier = PichiKeptSettings(\.overlayPosition, \.spokenSendEnabled, \.automaticDictionaryLearningEnabled)
        let directory = PichiMeetingUIFixtures.temporaryDirectory("PichiRussianPagesTests")
        defer {
            earlier.restore()
            try? FileManager.default.removeItem(at: directory)
        }
        // Three drop-downs belong to a setting that is on, and the overlay has another one at the top and at the bottom.
        settings.spokenSendEnabled = true
        settings.automaticDictionaryLearningEnabled = true
        let coordinator = try PichiMeetingUICoordinators.make(store: MeetingSessionStore(rootDirectory: directory))
        let pages: [(section: SettingsSection, position: SettingsStore.OverlayPosition, menus: [String])] = [
            (.general, .bottom, ["Язык интерфейса"]),
            (.dictation, .bottom, ["Звук записи", "Вставка текста", "Спрашивать после", "Задержка предложения"]),
            (.shortcuts, .bottom, ["Способ активации", "Клавиша отправки", "Задержка перед отправкой"]),
            (.overlay, .bottom, ["Размер индикатора"]),
            (.overlay, .top, ["Вид панели у выреза"]),
            (.fluidMeet, .bottom, ["Тип встречи по умолчанию", "Язык расшифровки встречи", "Срок хранения аудио"]),
        ]
        for page in pages {
            settings.overlayPosition = page.position
            let name = "Settings, \(page.section)"
            try await self.withPage(width: Self.settingsWidth, { self.settings(page.section, coordinator: coordinator) }, { host in
                for menu in page.menus { await self.checkMenu(menu, of: name, in: host) }
            })
        }
    }

    /// Hosts a page in the Russian interface, as tall as the longest one, so all of its controls are laid out.
    func withPage(width: CGFloat, @ViewBuilder _ content: () -> some View, _ body: (PichiMeetingUIHost) async throws -> Void) async throws {
        try await PichiInterfaceLanguageOverride.run(.russian) {
            let size = NSSize(width: width, height: 3000)
            let host = PichiMeetingUIHost(self.root(AnyView(content()), size: size, theme: try Self.theme(.light)), size: size)
            defer { host.close() }
            try await body(host)
        }
    }

    /// Opens the drop-down with this name and checks that it offers something and nothing in English.
    @discardableResult
    func checkMenu(_ name: String, of page: String, in host: PichiMeetingUIHost, sheet: NSWindow? = nil,
                   file: StaticString = #filePath, line: UInt = #line) async -> [String] {
        let window = sheet ?? host.window
        guard let view = window.contentView else { return [] }
        var options: [String] = []
        var seen: [String] = []
        // Once in a whole run, on a Mac in use, a click opened no menu, so a menu that stays away gets a second one.
        while options.isEmpty, seen.count < 2 {
            var found: [(name: String, menu: NSObject)] = []
            await host.settle(timeout: 5) {
                // `settle` lays out the page. A click into a window over it that has no layout yet goes past its controls.
                view.layoutSubtreeIfNeeded()
                found = AccessibilityTree.menus(under: view)
                return found.contains { $0.name == name }
            }
            guard let menu = found.first(where: { $0.name == name }) else {
                XCTFail("\(page) has no drop-down \(name), only \(found.map(\.name))", file: file, line: line)
                return []
            }
            let frame = window.convertFromScreen(AccessibilityTree.frame(of: menu.menu))
            let point = NSPoint(x: frame.midX, y: frame.midY)
            seen.append("\(frame) in \(view.frame), \(view.hitTest(point).map { "\(type(of: $0))" } ?? "nothing") there, key: \(window.isKeyWindow)")
            options = host.chooseFromMenu(at: point, in: sheet) ?? []
        }
        XCTAssertFalse(options.isEmpty, "\(name) offers nothing: \(seen)", file: file, line: line)
        // The interface languages stand there under their own names.
        let languages = PichiInterfaceLanguage.allCases.map(\.displayName)
        XCTAssertEqual(options.filter { Self.isUntranslated($0) && !languages.contains($0) }, [], "\(name) offers English options", file: file, line: line)
        return options
    }
}
