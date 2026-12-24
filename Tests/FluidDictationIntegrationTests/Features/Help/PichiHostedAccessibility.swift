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
    static func element(_ identifier: String, under root: NSObject) -> NSObject? { self.element("accessibilityIdentifier", identifier, under: root) }

    /// A button by what a person hears of it.
    static func element(labeled label: String, under root: NSObject) -> NSObject? { self.element("accessibilityLabel", label, under: root) }

    private static func element(_ name: String, _ value: String, under root: NSObject) -> NSObject? {
        var pending: [NSObject] = [root]
        var visited = 0
        while let node = pending.popLast(), visited < 10_000 {
            visited += 1
            if self.string(node, name) == value { return node }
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

    /// The drop-downs of the page from top to bottom, each with the name assistive apps say. A drop-down has its
    /// options only while it is open: `PichiMeetingUIHost.chooseFromMenu` opens one and reads them.
    static func menus(under root: NSObject) -> [(name: String, menu: NSObject)] {
        var found: [(name: String, menu: NSObject)] = []
        var visited = 0
        func walk(_ node: NSObject) {
            visited += 1
            guard visited < 10_000 else { return }
            if ["AXMenuButton", "AXPopUpButton"].contains(self.string(node, "accessibilityRole")) {
                let names = ["accessibilityLabel", "accessibilityTitle"].compactMap { self.string(node, $0) }
                found.append((names.first { !$0.isEmpty } ?? "", node))
            } else {
                self.children(of: node).forEach(walk)
            }
        }
        walk(root)
        return found
    }

    static func isOn(_ toggle: NSObject) -> Bool {
        let selector = NSSelectorFromString("accessibilityValue")
        guard toggle.responds(to: selector) else { return false }
        return (toggle.perform(selector)?.takeUnretainedValue() as? NSNumber)?.boolValue == true
    }

    /// The controls with this name, from top to bottom. What a control contains is part of it, not another control.
    static func elements(labelled label: String, under root: NSObject) -> [NSObject] {
        self.elements(with: label, in: ["accessibilityLabel", "accessibilityTitle"], under: root)
    }

    /// The controls whose name holds these words, from top to bottom: a row is named by all of its texts.
    static func controls(naming words: String, under root: NSObject) -> [NSObject] {
        var found: [NSObject] = []
        var visited = 0
        func walk(_ node: NSObject) {
            visited += 1
            guard visited < 10_000 else { return }
            if self.string(node, "accessibilityRole") == "AXButton", self.string(node, "accessibilityLabel")?.contains(words) == true {
                found.append(node)
            } else {
                self.children(of: node).forEach(walk)
            }
        }
        walk(root)
        return found
    }

    /// The plain texts with these words, from top to bottom. A text has its words as the value, not as a name.
    static func plainTexts(_ words: String, under root: NSObject) -> [NSObject] {
        self.elements(with: words, in: ["accessibilityLabel", "accessibilityValue"], under: root)
    }

    private static func elements(with text: String, in names: [String], under root: NSObject) -> [NSObject] {
        var found: [NSObject] = []
        var visited = 0
        func walk(_ node: NSObject) {
            visited += 1
            guard visited < 10_000 else { return }
            if names.contains(where: { self.string(node, $0) == text }) {
                found.append(node)
            } else {
                self.children(of: node).forEach(walk)
            }
        }
        walk(root)
        return found
    }

    /// Where the element is on screen.
    static func frame(of element: NSObject) -> NSRect {
        guard element.responds(to: NSSelectorFromString("accessibilityFrame")) else { return .zero }
        return (element.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue ?? .zero
    }

    /// Everything the page says: labels, values, titles, hints and placeholders. A control that has a number as its
    /// value, and an element without a role, tell a value given in words as its description.
    static func texts(under root: NSObject) -> Set<String> {
        let names = ["accessibilityLabel", "accessibilityValue", "accessibilityValueDescription", "accessibilityTitle", "accessibilityHelp",
                     "accessibilityPlaceholderValue"]
        var found: Set<String> = []
        var pending: [NSObject] = [root]
        var visited = 0
        while let node = pending.popLast(), visited < 20_000 {
            visited += 1
            for text in names.compactMap({ self.string(node, $0)?.trimmingCharacters(in: .whitespacesAndNewlines) }) where !text.isEmpty {
                found.insert(text)
            }
            pending.append(contentsOf: self.children(of: node))
        }
        return found
    }

    /// What the elements with such a name tell as their value, from top to bottom.
    static func values(ofElementsWhoseNameEndsWith ending: String, under root: NSObject) -> [String] {
        var found: [String] = []
        var visited = 0
        func walk(_ node: NSObject) {
            visited += 1
            guard visited < 10_000 else { return }
            if self.string(node, "accessibilityLabel")?.hasSuffix(ending) == true,
               let value = self.string(node, "accessibilityValueDescription") ?? self.string(node, "accessibilityValue") { found.append(value) }
            self.children(of: node).forEach(walk)
        }
        walk(root)
        return found
    }

    /// Everything an assistive app can read about the page, one element a line, for a failure message.
    static func describe(_ root: NSObject) -> String {
        let facts = ["Role", "Subrole", "Label", "Title", "Value", "ValueDescription", "Help", "Identifier", "PlaceholderValue"]
        var lines: [String] = []
        func walk(_ node: NSObject, _ depth: Int) {
            guard lines.count < 300 else { return }
            let told = facts.compactMap { fact -> String? in
                let selector = NSSelectorFromString("accessibility" + fact)
                guard node.responds(to: selector), let value = node.perform(selector)?.takeUnretainedValue() else { return nil }
                let text = self.text(of: value) ?? "\(value)"
                return text.isEmpty ? nil : "\(fact)=\(text.prefix(80))"
            }
            let frame = self.frame(of: node)
            let place = "(\(Int(frame.minX)),\(Int(frame.minY)),\(Int(frame.width)),\(Int(frame.height)))"
            lines.append(String(repeating: "  ", count: depth) + "\(type(of: node))".prefix(60) + " " + place + " " + told.joined(separator: " "))
            self.children(of: node).forEach { walk($0, depth + 1) }
        }
        walk(root, 0)
        return lines.joined(separator: "\n")
    }

    static func isEnabled(_ element: NSObject) -> Bool? {
        guard element.responds(to: NSSelectorFromString("isAccessibilityEnabled")) else { return nil }
        return element.value(forKey: "accessibilityEnabled") as? Bool
    }

    static func press(_ element: NSObject) {
        let selector = NSSelectorFromString("accessibilityPerformPress")
        guard element.responds(to: selector) else { return XCTFail("The element cannot be pressed") }
        _ = element.perform(selector)
    }

    /// Moves a slider one step up or down.
    static func change(_ slider: NSObject, by step: Int) {
        let selector = NSSelectorFromString(step > 0 ? "accessibilityPerformIncrement" : "accessibilityPerformDecrement")
        guard slider.responds(to: selector) else { return XCTFail("The element has no steps") }
        _ = slider.perform(selector)
    }

    private static func string(_ node: NSObject, _ name: String) -> String? {
        let selector = NSSelectorFromString(name)
        guard node.responds(to: selector) else { return nil }
        return self.text(of: node.perform(selector)?.takeUnretainedValue())
    }

    /// macOS 27 tells the name of a menu that SwiftUI draws as text with its font, every other fact as a plain string.
    private static func text(of value: Any?) -> String? {
        value as? String ?? (value as? NSAttributedString)?.string
    }

    private static func children(of node: NSObject) -> [NSObject] {
        let selector = NSSelectorFromString("accessibilityChildren")
        guard node.responds(to: selector), let children = node.perform(selector)?.takeUnretainedValue() as? [Any] else { return [] }
        return children.compactMap { $0 as? NSObject }
    }
}
