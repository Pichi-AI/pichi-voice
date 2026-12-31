import AppKit
import ApplicationServices

nonisolated extension DictionaryCorrectionRichField {
    /// The real field behind a formatted editor of a Chromium program.
    init(element: AXUIElement, pid: pid_t, canWrite: @escaping () -> Bool, read: @escaping () -> DictionaryCorrectionSnapshot) {
        let start = ProcessInfo.processInfo.systemUptime
        self.init(canWrite: { canWrite() && !Self.holdsModifier() },
            read: read,
            string: { range in
                var range = CFRange(location: range.location, length: range.length), text: CFTypeRef?
                let name = kAXStringForRangeParameterizedAttribute as CFString
                guard let encoded = AXValueCreate(.cfRange, &range),
                      AXUIElementCopyParameterizedAttributeValue(element, name, encoded, &text) == .success else { return nil }
                return text as? String
            },
            selected: {
                var text: CFTypeRef?
                return AXUIElementCopyAttributeValue(element, kAXSelectedTextAttribute as CFString, &text) == .success ? text as? String : nil
            },
            select: { AutomaticDictionaryCorrectionTracker.setSelectedRange($0, of: element) },
            type: { Self.type($0, into: pid) },
            pause: { usleep(10_000) },
            elapsed: { ProcessInfo.processInfo.systemUptime - start })
    }

    /// Command or Control would turn the typed word into a shortcut.
    private static func holdsModifier() -> Bool {
        !CGEventSource.flagsState(.hidSystemState).isDisjoint(with: [.maskCommand, .maskControl, .maskAlternate, .maskShift])
    }

    /// The same key event that direct typing of a dictation sends, in one piece and without modifiers.
    private static func type(_ word: String, into pid: pid_t) -> Bool {
        guard pid > 0, let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) else { return false }
        let units = Array(word.utf16)
        for event in [down, up] {
            event.flags = []
            event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            event.postToPid(pid)
        }
        return true
    }
}

nonisolated extension AutomaticDictionaryCorrectionTracker {
    enum WebField { case none, plain, rich, unknown }

    /// Asked once for a write: a whole new text put into a formatted editor by mistake would erase its formatting.
    static func webField(_ element: AXUIElement) -> WebField {
        var node: CFTypeRef?, children: CFTypeRef?
        switch AXUIElementCopyAttributeValue(element, "ChromeAXNodeId" as CFString, &node) {
        case .success: break
        case .cannotComplete, .invalidUIElement, .apiDisabled: return .unknown
        default: return .none
        }
        // The paragraphs of a formatted editor are children of the field.
        let answer = AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &children)
        return answer == .success && (children as? [AnyObject])?.isEmpty == true ? .plain : .rich
    }
}
