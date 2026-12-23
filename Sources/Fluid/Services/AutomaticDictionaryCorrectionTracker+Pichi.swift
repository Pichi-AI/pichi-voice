import Foundation

nonisolated struct DictionaryCorrectionSnapshot: Sendable {
    var value: String?
    var selection: NSRange?
    var focused = true
    var secure = false
    /// False when the program did not answer in time. That says nothing about the text or the focus.
    var isAnswered = true
    /// The keys pressed before this read began, nil when nobody counts them.
    var keys: Int?
}

nonisolated enum DictionaryCorrectionWrite {
    /// `refused`: the field would not take the write. `unsent`: something changed before it, so it may be tried again.
    case sent, refused, unsent
}

@MainActor
protocol DictionaryCorrectionEditor: AnyObject {
    var secondsSinceLastInput: TimeInterval { get }
    var keysPressed: Int? { get }
    func snapshot() -> DictionaryCorrectionSnapshot
    func replace(_ plan: DictionaryCorrectionReplacementPlan, selection: NSRange) -> Bool
}

extension DictionaryCorrectionEditor {
    var secondsSinceLastInput: TimeInterval { .infinity }
    var keysPressed: Int? { nil }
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
        let string = value as NSString, length = text.utf16.count
        guard length > 0, caret >= 0, caret <= string.length else { return nil }
        if caret >= length, string.substring(with: NSRange(location: caret - length, length: length)) == text {
            return NSRange(location: caret - length, length: length)
        }
        // A web editor may show an empty line as one line break and other quotes, dots, dashes or spaces.
        // It reports its caret one unit short for every line above. Only a single match counts.
        let wanted = self.fold(text.trimmingCharacters(in: .whitespacesAndNewlines)), shown = self.fold(value)
        guard !wanted.isEmpty, shown.count >= wanted.count else { return nil }
        var found: NSRange?
        for first in 0...(shown.count - wanted.count) {
            let start = shown[first].range.location, end = NSMaxRange(shown[first + wanted.count - 1].range)
            guard end >= caret - 2, zip(wanted, shown[first...]).allSatisfy({ $0.unit == $1.unit }) else { continue }
            let between = string.substring(with: NSRange(location: min(end, caret), length: abs(end - caret)))
            let lines = end > caret ? string.substring(to: end).filter(\.isNewline).count : 2
            guard abs(end - caret) <= lines, end > caret || between.allSatisfy({ $0.isNewline || (text.last?.isWhitespace == true && $0.isWhitespace) }) else { continue }
            guard found == nil else { return nil }
            found = NSRange(location: start, length: end - start)
        }
        return found
    }

    private static func fold(_ text: String) -> [(unit: UInt16, range: NSRange)] {
        var result: [(unit: UInt16, range: NSRange)] = [], offset = 0
        for character in text {
            let range = NSRange(location: offset, length: character.utf16.count)
            offset += range.length
            if character.isWhitespace {
                if let last = result.last, last.unit == 32 {
                    result[result.count - 1].range = NSUnionRange(last.range, range)
                } else { result.append((32, range)) }
                continue
            }
            let plain = "“”«»„".contains(character) ? "\"" : "‘’".contains(character) ? "'" : "\u{2010}\u{2011}\u{2013}\u{2014}\u{2212}".contains(character) ? "-" :
                character == "…" ? "..." : String(character)
            if plain == String(character) {
                for (index, unit) in plain.utf16.enumerated() { result.append((unit, NSRange(location: range.location + index, length: 1))) }
            } else {
                for unit in plain.utf16 { result.append((unit, range)) }
            }
        }
        return result
    }
}

nonisolated extension DictionaryCorrectionTextMap {
    /// Keeps the offsets of the delivered text, which history and audio use, when the field shows it differently.
    init?(delivered: String, shown: String) {
        self.init(originalText: delivered)
        if self.remap(to: shown) != nil, self.text.utf16.elementsEqual(shown.utf16) { return }
        guard shown.utf16.count == delivered.utf16.count else { return nil }
        self.init(originalText: shown)
    }
}

nonisolated enum DictionaryCorrectionTiming {
    /// A program that answers nothing for this long has left the field for good.
    static let silenceLimit = Duration.seconds(5)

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

    /// One read can bring the last letters of a word together with what was typed after it, such as "na. Next".
    /// A sign before another letter belongs to a name: "Node.js", "R&D".
    static func separate(_ change: AutomaticDictionaryTextChange, in text: String, candidate: NSRange?)
        -> (word: AutomaticDictionaryTextChange, rest: AutomaticDictionaryTextChange)? {
        guard let added = Range(change.newRange, in: text).map({ text[$0] }) else { return nil }
        func isLetter(_ index: String.Index) -> Bool { index < added.endIndex && (added[index].isLetter || added[index].isNumber) }
        let end = added.indices.first { !isLetter($0) && !(".+#&'’-_".contains(added[$0]) && isLetter(added.index(after: $0))) }
        guard let end, end > added.startIndex, change.oldRange.length > 0 ? !added[end...].contains(where: { $0.isLetter || $0.isNumber }) :
            candidate.map(NSMaxRange) == change.oldRange.location else { return nil }
        let word = NSRange(added.startIndex..<end, in: text), rest = NSRange(end..<added.endIndex, in: text)
        return (.init(oldRange: change.oldRange, newRange: word),
                .init(oldRange: NSRange(location: rest.location, length: 0), newRange: rest))
    }

    /// A single token has ended, but a replacement name may contain more words.
    /// Only an edit already in progress may grow past the dictated end this way.
    static func joinsPhrase(_ change: AutomaticDictionaryTextChange, in text: String, candidate: NSRange) -> Bool {
        guard change.oldRange.length == 0, change.oldRange.location == NSMaxRange(candidate),
              let added = Range(change.newRange, in: text), !text[..<added.lowerBound].hasSuffix(".") else { return false }
        let part = text[added]
        return part.contains(where: \.isWhitespace) && !part.contains { $0.isNewline || ",!?;:.".contains($0) }
    }

    static func delay(selection: NSRange?, candidate: NSRange?, inactivity: UInt64) -> UInt64 {
        guard let selection, let candidate else { return inactivity }
        return AutomaticDictionaryCorrectionDetector.selectionTouchesCandidate(selection, candidateRange: candidate) ? inactivity : 0
    }
}

/// One place where a correction was repeated.
nonisolated struct DictionaryCorrectionPlace: Sendable {
    var range: NSRange
    let written: String
    let dictated: String

    static func follow(_ places: [Self], from old: String, to new: String) -> [Self] {
        guard let change = AutomaticDictionaryCorrectionDetector.textChange(before: old, after: new) else { return places }
        return places.map { place in
            var place = place
            place.range = DictionaryCorrectionReplacementPlan.project(place.range, replacing: change.oldRange, withLength: change.newRange.length) ??
                NSRange(location: NSNotFound, length: 0)
            return place
        }
    }
}

nonisolated extension DictionaryCorrectionReplacementPlan {
    /// Returns the dictated spelling to every place that still holds our word. Anything else there belongs to the person.
    static func undoing(_ places: [DictionaryCorrectionPlace], in value: String) -> (plan: Self?, isComplete: Bool) {
        func holds(_ word: String, _ place: DictionaryCorrectionPlace) -> Bool {
            self.exactTermRanges(of: word, in: value, scope: place.range) == [place.range]
        }
        let ours = places.filter { holds($0.written, $0) }.sorted { $0.range.location < $1.range.location }
        let isComplete = places.allSatisfy { holds($0.written, $0) || holds($0.dictated, $0) }
        guard !ours.isEmpty else { return (nil, isComplete) }
        let text = NSMutableString(string: value)
        for place in ours.reversed() { text.replaceCharacters(in: place.range, with: place.dictated) }
        return (Self(source: value, ranges: ours.map(\.range), replacements: ours.map(\.dictated), text: text as String), isComplete)
    }

    /// Undo in a field that is no longer watched. nil when the field cannot be read or written now.
    static func undoLeft(_ places: [DictionaryCorrectionPlace], value: String, read: () -> DictionaryCorrectionSnapshot,
                         write: (Self, NSRange, NSRange) -> DictionaryCorrectionWrite, pause: () -> Void = {}) -> Bool? {
        let snapshot = read()
        guard snapshot.focused, !snapshot.secure, let current = snapshot.value, let selection = snapshot.selection else { return nil }
        let undo = self.undoing(DictionaryCorrectionPlace.follow(places, from: value, to: current), in: current)
        guard let plan = undo.plan else { return undo.isComplete }
        guard let after = plan.mappedRange(selection), write(plan, selection, after) == .sent else { return nil }
        for _ in 0..<16 {
            if read().value?.utf16.elementsEqual(plan.text.utf16) == true { return undo.isComplete }
            pause()
        }
        return nil
    }
}

nonisolated extension DictionaryCorrectionReplacementPlan {
    /// Selection can be applied or reported later than the AX call returns, also when that call timed out.
    /// Pair an unconfirmed selection with a restore, but never move a different
    /// caret, write after a changed snapshot, or retry a dispatched write.
    func writeOnce(scope: NSRange, before: NSRange, after: NSRange,
                   access: (canSelect: Bool, canSetValue: Bool),
                   canWrite: () -> Bool = { true }, read: () -> DictionaryCorrectionSnapshot,
                   select: (NSRange) -> Bool, send: (String, Bool) -> Bool,
                   pause: () -> Void = {}) -> DictionaryCorrectionWrite {
        /// The person's next key would erase a text we left selected.
        func putBack() {
            for _ in 0..<30 {
                let snapshot = read()
                if snapshot.isAnswered {
                    guard self.isCurrent(in: snapshot.value), snapshot.selection == scope else { return }
                    if select(before) { return }
                }
                pause()
            }
        }
        let (canSelect, canSetValue) = access
        guard canSelect || canSetValue else { return .refused }
        let initial = read()
        guard initial.focused, !initial.secure, self.isCurrent(in: initial.value), initial.selection == before, canWrite() else { return .unsent }
        let updated = NSRange(location: scope.location, length: scope.length + self.text.utf16.count - self.sourceText.utf16.count)
        guard Self.isValid(updated, in: self.text) else { return .refused }
        if canSelect {
            guard select(scope) else { putBack(); return .refused }
            let checked = read()
            guard checked.isAnswered else { putBack(); return .refused }
            guard self.isCurrent(in: checked.value) else { return .unsent }
            guard checked.selection == scope else {
                if checked.selection == before { _ = select(before) }
                return checked.selection == before ? .refused : .unsent
            }
            guard checked.focused, canWrite() else { putBack(); return .unsent }
        }
        let sent = send(canSelect ? (self.text as NSString).substring(with: updated) : self.text, canSelect)
        var echo = read()
        // A whole value also moves the caret, so wait until the field shows it and put the caret back.
        for _ in 0..<10 where !echo.isAnswered || (sent && !canSelect && self.isCurrent(in: echo.value)) { pause(); echo = read() }
        guard let caret = echo.selection else { return sent ? .sent : .refused }
        let matches = echo.value?.utf16.elementsEqual(self.text.utf16) == true
        if matches, caret == before || caret == scope || caret == NSRange(location: NSMaxRange(updated), length: 0) ||
            caret == NSRange(location: self.text.utf16.count, length: 0) {
            _ = select(after)
        } else if canSelect, self.isCurrent(in: echo.value) {
            if caret == scope { _ = select(before) } else if sent, caret == NSRange(location: NSMaxRange(updated), length: 0) { _ = select(after) }
        }
        return sent || matches ? .sent : .refused
    }
}
