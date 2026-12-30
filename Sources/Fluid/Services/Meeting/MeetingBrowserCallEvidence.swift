import ApplicationServices
import Foundation

/// URL presence alone cannot distinguish a connected call from its post-call page.
nonisolated enum MeetingBrowserCallState: Equatable {
    case unknown
    case inCall
    case ended
}

/// Positive controls observed on Google Meet's English post-call and connected-call pages.
/// Unrecognised/localised copy stays unknown; it must never become an inferred end.
nonisolated struct MeetingBrowserCallEvidence {
    private var leftHeading = false
    private var rejoinButton = false
    private var leaveButton = false
    private var missedControl = false

    static func supports(_ url: BrowserTabURL) -> Bool {
        url.host.lowercased() == "meet.google.com" && MeetingInCallURLMatcher.isInCallURL(host: url.host, path: url.path)
    }

    mutating func observe(role: String, label: String) {
        let label = label.trimmingCharacters(in: .whitespacesAndNewlines)
        if role == "AXHeading", label == "You left the meeting" { self.leftHeading = true }
        if role == "AXButton", label == "Rejoin" { self.rejoinButton = true }
        if role == "AXButton", label == "Leave call" { self.leaveButton = true }
    }

    mutating func observeControl(role: String, read: (String) -> (AXError, String?)) {
        for attribute in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute] {
            let (status, value) = read(attribute as String)
            // A missing attribute is normal. A timeout could have hidden
            // a contradictory control while the page was changing.
            guard status != .cannotComplete, status != .invalidUIElement else {
                self.missedControl = true
                return
            }
            if status == .success, let value, !value.isEmpty {
                self.observe(role: role, label: value)
                return
            }
        }
    }

    var state: MeetingBrowserCallState {
        guard !self.missedControl else { return .unknown }
        if self.leftHeading, self.rejoinButton, !self.leaveButton { return .ended }
        if self.leaveButton, !self.leftHeading, !self.rejoinButton { return .inCall }
        return .unknown
    }
}

/// Runs on the browser reader's existing utility queue with the same AX messaging timeout.
/// Reads only labels of buttons/headings; never records page text, meeting IDs or participants.
nonisolated enum MeetingBrowserCallAXReader {
    private static let maxElements = 160
    private static let maxDepth = 10
    private static let maxChildren = 32
    private static let leafRoles: Set<String> = ["AXStaticText", "AXImage", "AXLink", "AXTextField", "AXTextArea", "AXHeading", "AXButton"]

    static func state(webArea: AXUIElement, url: BrowserTabURL) -> MeetingBrowserCallState {
        guard MeetingBrowserCallEvidence.supports(url) else { return .unknown }
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(150))
        var evidence = MeetingBrowserCallEvidence()
        var pending: [(AXUIElement, Int)] = [(webArea, 0)]
        var index = 0
        while index < pending.count, index < Self.maxElements {
            guard ContinuousClock.now < deadline else { return .unknown }
            let (element, depth) = pending[index]
            index += 1
            // A timeout on the application is not inherited by these
            // descendants. Keep a stalled control inside the scan budget.
            _ = AXUIElementSetMessagingTimeout(element, 0.025)
            guard let role = self.string(element, attribute: kAXRoleAttribute as String).1 else { return .unknown }
            if role == "AXHeading" || role == "AXButton" {
                evidence.observeControl(role: role) { self.string(element, attribute: $0) }
            }
            guard depth < Self.maxDepth, !Self.leafRoles.contains(role) else { continue }
            var childrenValue: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenValue)
            if status == .cannotComplete { return .unknown }
            guard status == .success, let children = childrenValue as? [AXUIElement] else { continue }
            let remaining = Self.maxElements - pending.count
            guard remaining > 0 else { break }
            for child in children.prefix(min(Self.maxChildren, remaining)) {
                pending.append((child, depth + 1))
            }
        }
        return evidence.state
    }

    private static func string(_ element: AXUIElement, attribute: String) -> (AXError, String?) {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        return (result, result == .success ? value as? String : nil)
    }
}
