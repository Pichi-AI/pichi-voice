@testable import FluidVoice_Debug
import SwiftUI
import XCTest

/// Pichi: the shared button look fixes the width of what it is put on. On a group it would keep the texts between the
/// buttons on one line, and they would run out of the page, so our own pages put it on each button.
@MainActor
final class PichiAccountPageLayoutTests: XCTestCase {
    private let width: CGFloat = 420

    /// How wide the page becomes when it is offered `width`.
    private func laidOutWidth(of page: some View) -> CGFloat {
        NSHostingController(rootView: page.appTheme(.light).environment(\.locale, AppLocalization.locale))
            .sizeThatFits(in: NSSize(width: self.width, height: 10_000)).width
    }

    private func assertFits(_ name: String, line: UInt = #line, _ page: () -> some View) {
        for language in [PichiInterfaceLanguage.russian, .english] {
            PichiInterfaceLanguageOverride.run(language) {
                XCTAssertLessThanOrEqual(self.laidOutWidth(of: page()), self.width + 0.5, "\(name) runs out of the page in \(language)", line: line)
            }
        }
    }

    func testTheLookOnAGroupRunsOutOfThePage() {
        let group = VStack(alignment: .leading) {
            Text(verbatim: String(repeating: "A sentence beside a button. ", count: 6))
            Button("OK") {}
        }
        XCTAssertGreaterThan(self.laidOutWidth(of: group.fluidAction()), self.width, "Otherwise the other tests here prove nothing")
        XCTAssertLessThanOrEqual(self.laidOutWidth(of: group), self.width + 0.5)
    }

    func testTheAccountPageKeepsToItsWidth() async throws {
        let flow = try await CloudRetryFlow.start(name: "AccountPageLayout")
        addTeardownBlock { @MainActor in
            await flow.stop()
            flow.remove()
        }
        func page() -> some View { DesktopAccountView(account: flow.account, publication: flow.service, signOut: {}, profiles: flow.profiles) }
        XCTAssertEqual(flow.account.state, .signedIn)
        self.assertFits("The page of an account", page)

        await flow.account.logout()
        XCTAssertEqual(flow.account.state, .signedOut)
        self.assertFits("The page without an account", page)

        // Closed for sign-in, the page explains it beside the button.
        await flow.stop()
        XCTAssertFalse(flow.account.isSignInAvailable)
        self.assertFits("The page of a closed account", page)
    }

    func testTheBrandSectionKeepsToItsWidth() {
        self.assertFits("The brand section") { BrandSettingsSection() }
    }
}
