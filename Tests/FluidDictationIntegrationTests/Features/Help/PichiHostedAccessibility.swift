import AppKit
import XCTest

/// Lets a test read a hosted SwiftUI view the way an assistive app does. macOS 26 builds the view's
/// accessibility objects only after such an app has set this attribute on the application; without it
/// the view has neither text nor buttons to find. macOS 27 builds them for every window in front.
@MainActor
enum PichiHostedAccessibility {
    static func turnOn(for test: XCTestCase) {
        self.set(true)
        test.addTeardownBlock { @MainActor in self.set(false) }
    }

    private static func set(_ isOn: Bool) {
        // Called by selector because the Swift name is deprecated and AppKit has no other in-process setter.
        let selector = NSSelectorFromString("accessibilitySetValue:forAttribute:")
        _ = NSApplication.shared.perform(selector, with: NSNumber(value: isOn), with: "AXEnhancedUserInterface")
    }
}

/// SwiftUI exposes its controls to AppKit accessibility as elements under the hosting view.
/// Reached through the informal NSAccessibility methods, as assistive apps do.
@MainActor
enum AccessibilityTree {
    static func element(_ identifier: String, under root: NSObject) -> NSObject? {
        var pending: [NSObject] = [root]
        var visited = 0
        while let node = pending.popLast(), visited < 10_000 {
            visited += 1
            if self.string(node, "accessibilityIdentifier") == identifier { return node }
            pending.append(contentsOf: self.children(of: node))
        }
        return nil
    }

    /// The labels and values under a hosted view: what a person hears of the page.
    static func texts(under root: NSObject) -> [String] {
        var found: [String] = []
        var pending: [NSObject] = [root]
        var visited = 0
        while let node = pending.popLast(), visited < 10_000 {
            visited += 1
            found += ["accessibilityLabel", "accessibilityValue"].compactMap { self.string(node, $0) }
            pending.append(contentsOf: self.children(of: node))
        }
        return found
    }

    static func press(_ element: NSObject) {
        let selector = NSSelectorFromString("accessibilityPerformPress")
        guard element.responds(to: selector) else { return XCTFail("The element cannot be pressed") }
        _ = element.perform(selector)
    }

    private static func string(_ node: NSObject, _ name: String) -> String? {
        let selector = NSSelectorFromString(name)
        guard node.responds(to: selector) else { return nil }
        return node.perform(selector)?.takeUnretainedValue() as? String
    }

    private static func children(of node: NSObject) -> [NSObject] {
        let selector = NSSelectorFromString("accessibilityChildren")
        guard node.responds(to: selector), let children = node.perform(selector)?.takeUnretainedValue() as? [Any] else { return [] }
        return children.compactMap { $0 as? NSObject }
    }
}
