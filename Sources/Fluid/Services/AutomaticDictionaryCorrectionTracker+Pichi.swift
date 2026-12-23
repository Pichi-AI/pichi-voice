import Foundation

nonisolated struct DictionaryCorrectionSnapshot: Sendable {
    var value: String?
    var selection: NSRange?
    var focused = true
    var secure = false
}

@MainActor
protocol DictionaryCorrectionEditor: AnyObject {
    var secondsSinceLastInput: TimeInterval { get }
    func snapshot() -> DictionaryCorrectionSnapshot
    func replace(_ plan: DictionaryCorrectionReplacementPlan, selection: NSRange) -> Bool
}

extension DictionaryCorrectionEditor {
    var secondsSinceLastInput: TimeInterval { .infinity }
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

    /// In "Orbit  now" the common prefix diff places the new space after
    /// the old one. Prefer the active edit even without a caret notification.
    static func alignSpace(_ change: AutomaticDictionaryTextChange, in text: String, candidate: NSRange?) -> AutomaticDictionaryTextChange {
        let start = change.newRange.location, string = text as NSString
        guard change.oldRange.length == 0, change.newRange.length == 1,
              let candidate, NSMaxRange(candidate) == start - 1, start > 0,
              string.character(at: start) == 32, string.character(at: start - 1) == 32 else { return change }
        return .init(oldRange: NSRange(location: start - 1, length: 0), newRange: NSRange(location: start - 1, length: 1))
    }

    /// A single token has ended, but a replacement name may contain more words.
    /// Only an edit already in progress may grow past the dictated end this way.
    static func joinsPhrase(_ change: AutomaticDictionaryTextChange, in text: String, candidate: NSRange) -> Bool {
        guard change.oldRange.length == 0, change.oldRange.location == NSMaxRange(candidate),
              let added = Range(change.newRange, in: text) else { return false }
        let part = text[added]
        return part.contains(where: \.isWhitespace) && !part.contains { $0.isNewline || ",!?;:.".contains($0) }
    }

    static func delay(selection: NSRange?, candidate: NSRange?, inactivity: UInt64) -> UInt64 {
        guard let selection, let candidate else { return inactivity }
        return AutomaticDictionaryCorrectionDetector.selectionTouchesCandidate(selection, candidateRange: candidate) ? inactivity : 0
    }
}

extension DictionaryCorrectionReplacementPlan {
    /// A subsequent correction of the same word may have replaced a prior
    /// automatic spelling. Undo restores the exact dictated case in each place.
    func preservingOriginalSpellings(in map: DictionaryCorrectionTextMap, scope: NSRange) -> Self {
        let original = map.originalText as NSString
        let before = NSMutableString(string: self.sourceText)
        var delta = 0, ranges: [NSRange] = []
        for range in self.ranges {
            let local = NSRange(location: range.location - scope.location, length: range.length)
            guard let origin = map.originalRange(for: local) else { return self }
            let restored = original.substring(with: origin)
            let projected = NSRange(location: range.location + delta, length: range.length)
            before.replaceCharacters(in: projected, with: restored)
            ranges.append(NSRange(location: projected.location, length: origin.length))
            delta += origin.length - range.length
        }
        return Self(source: before as String, ranges: ranges, replacements: self.replacements, text: self.text)
    }

    /// Only the user-edited occurrence may have changed since this batch.
    func reversingRepeats(afterRestoring restored: NSRange, in value: String, scope: NSRange) -> Self? {
        guard let change = AutomaticDictionaryCorrectionDetector.textChange(before: self.text, after: value),
              change.newRange.location >= scope.location + restored.location,
              NSMaxRange(change.newRange) <= scope.location + NSMaxRange(restored),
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

extension DictionaryCorrectionReplacementPlan {
    /// Selection can be applied or reported later than the successful AX call.
    /// Pair an unconfirmed selection with a restore, but never move a different
    /// caret, write after a changed snapshot, or retry a dispatched write.
    nonisolated func writeOnce(scope: NSRange, before: NSRange, after: NSRange,
                               access: (canSelect: Bool, canSetValue: Bool),
                               canWrite: () -> Bool = { true }, read: () -> DictionaryCorrectionSnapshot,
                               select: (NSRange) -> Bool, send: (String, Bool) -> Bool) -> Bool {
        func current() -> DictionaryCorrectionSnapshot? {
            let snapshot = read()
            return snapshot.focused && !snapshot.secure ? snapshot : nil
        }
        let (canSelect, canSetValue) = access
        guard canSelect || canSetValue, let initial = current(),
              self.isCurrent(in: initial.value), initial.selection == before, canWrite() else { return false }
        let updated = NSRange(location: scope.location, length: scope.length + self.text.utf16.count - self.sourceText.utf16.count)
        guard Self.isValid(updated, in: self.text) else { return false }
        if canSelect {
            guard select(scope) else { return false }
            guard let checked = current(), self.isCurrent(in: checked.value) else { return false }
            guard checked.selection == scope else {
                if checked.selection == before { _ = select(before) }
                return false
            }
        }
        let sent = canWrite() && send(canSelect ? (self.text as NSString).substring(with: updated) : self.text, canSelect)
        guard let echo = current(), let caret = echo.selection else { return sent }
        let matches = echo.value?.utf16.elementsEqual(self.text.utf16) == true
        if matches, caret == before || caret == scope || caret == NSRange(location: NSMaxRange(updated), length: 0) ||
            caret == NSRange(location: self.text.utf16.count, length: 0) {
            _ = select(after)
        } else if canSelect, self.isCurrent(in: echo.value) {
            if caret == scope { _ = select(before) } else if sent, caret == NSRange(location: NSMaxRange(updated), length: 0) { _ = select(after) }
        }
        return sent || matches
    }
}
