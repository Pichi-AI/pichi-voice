import SwiftUI
import XCTest
@testable import PichiVoiceMobile

/// iOS looks at the fields when a page leaves and offers to save a filled password.
@MainActor
final class MobilePasswordLeavingTests: XCTestCase {
    private struct Page: View {
        @State var password = "synthetic-only"
        let isCleared: Bool
        var body: some View {
            NavigationStack {
                List {
                    if self.isCleared { self.field.clearsPasswordBeforeLeaving { self.password = "" } } else { self.field }
                }
            }
        }

        private var field: some View { SecureField("Password", text: self.$password) }
    }

    func testThePasswordIsGoneBeforeItsPageLeaves() async throws {
        for isCleared in [false, true] {
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
            let window = UIWindow(windowScene: scene), tabs = UITabBarController()
            tabs.viewControllers = [UIHostingController(rootView: Page(isCleared: isCleared)), UIViewController()]
            window.rootViewController = tabs
            window.makeKeyAndVisible()
            defer { window.isHidden = true }
            var field: UITextField?
            for _ in 0..<100 where field?.text != "synthetic-only" {
                try await Task.sleep(for: .milliseconds(20))
                field = Self.secureField(in: window)
            }
            XCTAssertEqual(field?.text, "synthetic-only")
            tabs.selectedIndex = 1
            // Asked in the same turn of the main thread, as the system does.
            tabs.view.layoutIfNeeded()
            XCTAssertEqual(field?.text, isCleared ? "" : "synthetic-only")
            tabs.selectedIndex = 0
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(Self.secureField(in: window)?.text, isCleared ? "" : "synthetic-only")
        }
    }

    private static func secureField(in view: UIView) -> UITextField? {
        if let field = view as? UITextField, field.isSecureTextEntry { return field }
        for child in view.subviews { if let found = self.secureField(in: child) { return found } }
        return nil
    }
}
