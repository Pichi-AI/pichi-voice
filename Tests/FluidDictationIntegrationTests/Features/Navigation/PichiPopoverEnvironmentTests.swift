@testable import FluidVoice_Debug
import SwiftUI
import XCTest

/// A pop-up is a window of its own, so it knows only the theme and the language its presenting view hands over.
@MainActor
final class PichiPopoverEnvironmentTests: XCTestCase {
    private final class Model: ObservableObject {
        @Published var isOpen = false
        @Published var scheme = ColorScheme.dark
        @Published var language = "en"
        private(set) var menu: String?

        func menuIsDrawn(theme: AppTheme, locale: Locale) {
            self.menu = "\(theme.variant == .dark ? "dark" : "light") \(locale.identifier)"
        }
    }

    private struct Menu: View {
        let model: Model
        @Environment(\.theme) private var theme
        @Environment(\.locale) private var locale

        var body: some View {
            let _ = self.model.menuIsDrawn(theme: self.theme, locale: self.locale)
            Text(verbatim: "Menu").frame(width: 120, height: 60)
        }
    }

    private struct Page: View {
        @ObservedObject var model: Model

        var body: some View {
            Text(verbatim: "Page")
                .fluidPopover(isPresented: self.$model.isOpen) { Menu(model: self.model) }
                .environment(\.locale, Locale(identifier: self.model.language))
                .appTheme(.adaptive(accent: .purple, colorScheme: self.model.scheme))
        }
    }

    func testAMenuFirstOpenedAfterAChangeHasTheNewThemeAndLanguage() async {
        let model = Model()
        let host = PichiMeetingUIHost(Page(model: model), size: NSSize(width: 400, height: 300))
        defer { host.close() }
        await host.settle(timeout: 0.3)

        // The page has been on screen in dark and English, and its menu was not opened there.
        model.scheme = .light
        model.language = "ru"
        await host.settle(timeout: 0.3)
        XCTAssertNil(model.menu)
        model.isOpen = true
        await host.settle(timeout: 3) { model.menu != nil }
        XCTAssertEqual(model.menu, "light ru")

        model.scheme = .dark
        model.language = "en"
        await host.settle(timeout: 3) { model.menu == "dark en" }
        XCTAssertEqual(model.menu, "dark en", "An open menu follows a change too")
    }
}
