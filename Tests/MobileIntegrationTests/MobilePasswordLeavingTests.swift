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
                if self.isCleared { self.list.clearsPasswordsBeforeLeaving() } else { self.list }
            }
        }

        private var list: some View {
            List {
                SecureField("Password", text: self.$password)
                ForEach(0..<100, id: \.self) { Text(verbatim: "Row \($0)") }
            }
        }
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

    func testAPasswordThatScrollsAwayStays() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: Page(isCleared: true))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        for _ in 0..<100 where Self.secureField(in: window)?.text != "synthetic-only" { try await Task.sleep(for: .milliseconds(20)) }
        let list = try XCTUnwrap(Self.list(in: window))
        list.setContentOffset(CGPoint(x: 0, y: 2000), animated: false)
        try await Task.sleep(for: .milliseconds(400))
        let field = Self.secureField(in: window)
        XCTAssertTrue(field == nil || field?.convert(field?.bounds ?? .zero, to: window).maxY ?? 0 < 0, "The row has to be out of sight")
        list.setContentOffset(CGPoint(x: 0, y: -list.adjustedContentInset.top), animated: false)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(Self.secureField(in: window)?.text, "synthetic-only")
    }

    private static func list(in view: UIView) -> UICollectionView? {
        if let list = view as? UICollectionView { return list }
        for child in view.subviews { if let found = self.list(in: child) { return found } }
        return nil
    }

    private static func secureField(in view: UIView) -> UITextField? {
        if let field = view as? UITextField, field.isSecureTextEntry { return field }
        for child in view.subviews { if let found = self.secureField(in: child) { return found } }
        return nil
    }
}
