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

    /// The switches of the page from top to bottom. The app draws them itself, so there is no native control to
    /// find; to assistive apps each is a checkbox of the toggle kind with its state as the value.
    static func switches(under root: NSObject) -> [NSObject] {
        var found: [NSObject] = []
        var visited = 0
        func walk(_ node: NSObject) {
            visited += 1
            guard visited < 10_000 else { return }
            if self.string(node, "accessibilitySubrole") == "AXToggle" { found.append(node) }
            self.children(of: node).forEach(walk)
        }
        walk(root)
        return found
    }

    static func isOn(_ toggle: NSObject) -> Bool {
        let selector = NSSelectorFromString("accessibilityValue")
        guard toggle.responds(to: selector) else { return false }
        return (toggle.perform(selector)?.takeUnretainedValue() as? NSNumber)?.boolValue == true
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
