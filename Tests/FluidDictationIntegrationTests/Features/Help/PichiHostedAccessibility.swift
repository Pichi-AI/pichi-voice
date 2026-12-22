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
