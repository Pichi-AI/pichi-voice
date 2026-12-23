import Foundation

nonisolated struct DictionaryCorrectionSnapshot: Sendable {
    var value: String?
    var selection: NSRange?
    var focused = true
    var secure = false
}

@MainActor
protocol DictionaryCorrectionEditor: AnyObject {
    func snapshot() -> DictionaryCorrectionSnapshot
    func replace(_ plan: DictionaryCorrectionReplacementPlan, selection: NSRange) -> Bool
}

typealias DictionaryCorrectionSchedule = @MainActor (Duration, @escaping @MainActor () -> Void) -> Task<Void, Never>

@MainActor
func dictionaryCorrectionSchedule(_ delay: Duration, action: @escaping @MainActor () -> Void) -> Task<Void, Never> {
    Task {
        do { try await Task.sleep(for: delay) } catch { return }
        if !Task.isCancelled { action() }
    }
}

/// An AX operation must not outlive the field that authorized it.
nonisolated final class DictionaryCorrectionLease: @unchecked Sendable {
    private let lock = NSLock()
    private var valid = true
    var active: Bool { self.lock.withLock { self.valid } }
    func end() { self.lock.withLock { self.valid = false } }
}

nonisolated enum DictionaryCorrectionAnchor {
    static func range(of text: String, value: String, caret: Int) -> NSRange? {
        let value = value as NSString, length = text.utf16.count
        guard length > 0, caret >= length, caret <= value.length else { return nil }
        for end in [caret, caret - 1, caret - 2] where end >= length {
            let range = NSRange(location: end - length, length: length)
            let actual = value.substring(with: range)
            if actual == text || self.straightQuotes(actual) == self.straightQuotes(text) { return range }
            if end == 0 || ![10, 13].contains(value.character(at: end - 1)) { break }
        }
        return nil
    }

    private static func straightQuotes(_ text: String) -> String {
        String(text.map { "“”«»".contains($0) ? "\"" : "‘’".contains($0) ? "'" : $0 })
    }
}

nonisolated enum DictionaryCorrectionTiming {
    /// After a pending edit was taken back, a change outside the dictation
    /// moves its anchor without evaluating the discarded candidate.
    static func shiftedInsertion(_ insertion: NSRange, for change: AutomaticDictionaryTextChange) -> NSRange? {
        if NSMaxRange(change.oldRange) <= insertion.location {
            return NSRange(location: insertion.location + change.newRange.length - change.oldRange.length, length: insertion.length)
        }
        return change.oldRange.location >= NSMaxRange(insertion) ? insertion : nil
    }

    static func delay(selection: NSRange?, candidate: NSRange?, inactivity: UInt64) -> UInt64 {
        guard let selection, let candidate else { return inactivity }
        return AutomaticDictionaryCorrectionDetector.selectionTouchesCandidate(selection, candidateRange: candidate) ? inactivity : 0
    }
}

extension DictionaryCorrectionReplacementPlan {
    /// Only the user-edited occurrence may have changed since this batch.
    func reversingRepeats(afterRestoring restored: NSRange, in value: String, scope: NSRange) -> Self? {
        guard let change = AutomaticDictionaryCorrectionDetector.textChange(before: self.text, after: value),
              NSIntersectionRange(change.newRange, NSRange(location: scope.location + restored.location,
                  length: restored.length)).length > 0,
              let inverse = Self(undoing: self, in: self.text) else { return nil }
        var edits = [NSRange]()
        let result = NSMutableString(string: value)
        for (range, word) in zip(inverse.ranges, inverse.replacements).reversed() {
            guard NSIntersectionRange(range, change.oldRange).length == 0,
                  let projected = Self.project(range, replacing: change.oldRange, withLength: change.newRange.length),
                  Self.isValid(projected, in: value) else { return nil }
            result.replaceCharacters(in: projected, with: word)
            edits.append(projected)
        }
        return Self(source: value, ranges: edits.reversed(), replacements: inverse.replacements, text: result as String)
    }
}
