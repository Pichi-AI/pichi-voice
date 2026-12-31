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
    /// Nobody had pressed a key for a while when this read began, nil when that is not known.
    var isRested: Bool?
    /// A formatted web editor, where every word is typed over in its own place.
    var isRich = false
}

/// What is known about the field itself, whichever of its dictations is corrected.
nonisolated struct DictionaryCorrectionField {
    /// What it showed before the dictation: often the hint of an empty field.
    var textBefore: String?
    /// It does not answer. That does not say that a word is finished.
    var isPaused = false
    /// Another field has the focus.
    var hasLeft = false
    /// The keys pressed when its text was last known to show all of them.
    private(set) var keys = 0
    /// A caret can run ahead of its letters. Its steps count when the next read confirms them.
    private var steps = 0
    /// Keys counted for letters that were taken back and typed again. A program that is several letters behind can look the same
    /// until its next read.
    private(set) var guessed = 0

    init(keys: Int = 0) { self.keys = keys }

    /// Counts the keys a read explains. A letter can appear long after its key was pressed, but not after a rest,
    /// and a selection shows whatever was typed before it.
    mutating func count(_ change: AutomaticDictionaryTextChange?, from last: NSRange?, to selection: NSRange?, pressed: Int, began: Int?, isRested: Bool) {
        let steps = self.steps
        self.steps = 0
        // More letters than keys: it was behind.
        if let change, change.newRange.length > pressed - self.keys { self.keys -= self.guessed }
        self.guessed = 0
        guard !isRested, selection.map({ $0.length > 0 }) != true else {
            self.keys = began ?? pressed
            return
        }
        var explained = 0
        if let change, let last, last.length > 0 {
            // One key replaces a whole selection.
            explained = max(1, last.length + change.newRange.length - change.oldRange.length)
        } else if let change {
            // Several letters can go with one key as well: held down, or pressed over a selection nobody has read.
            explained = max(1, change.newRange.length)
            if last?.location == NSMaxRange(change.oldRange) { explained += steps }
            // Letters taken back and typed again between two reads, each with a key of its own.
            let retyped = (last?.location ?? 0) - change.oldRange.location + (selection?.location ?? NSMaxRange(change.newRange)) - change.newRange.location
            if last != nil, steps == 0, retyped > explained, (retyped...(retyped + 1)).contains(pressed - self.keys) {
                self.guessed = retyped - explained
                explained = retyped
            }
        } else if let last, let selection, selection.location != last.location {
            self.steps = steps + abs(selection.location - last.location)
        } else {
            explained = steps
        }
        self.keys = min(pressed, self.keys + explained)
    }

    /// This key shows no letter: it has changed the keyboard layout.
    mutating func countLayoutKey(pressed: Int) { self.keys = min(pressed, self.keys + 1) }

    /// The next recording began with a modifier alone, so every counted key belongs to the word.
    mutating func countModifier() { self.keys -= 1 }

    /// The focus is back. The keys pressed until then belong to another field.
    mutating func comeBack(pressed: Int?) {
        if self.hasLeft, let pressed { self.keys = pressed }
        self.hasLeft = false
    }

    /// Claude, ChatGPT and Slack give the hint of an empty field as its text: the one from before the dictation,
    /// or another one with more letters than keys were pressed.
    func hasLost(_ dictation: NSRange, by change: AutomaticDictionaryTextChange, showing value: String, selection: NSRange, pressed: Int?) -> Bool {
        let gone = NSIntersectionRange(change.oldRange, dictation), isWhole = gone == dictation
        guard gone.length * 2 > dictation.length else { return false }
        let isBefore = value.trimmingCharacters(in: .whitespacesAndNewlines) == self.textBefore
        if change.newRange.length == 0 || isBefore && isWhole { return isWhole || isBefore }
        guard selection.length == 0 else {
            // A word typed or pasted over another one is a correction, even if the field showed the same text before.
            return isBefore && !(selection.length < dictation.length && NSIntersectionRange(selection, change.oldRange) == change.oldRange)
        }
        return pressed.map { change.newRange.length > max(1, $0 - self.keys) } ?? isBefore
    }
}

nonisolated enum DictionaryCorrectionWrite: Equatable {
    /// `refused`: the field would not take the write. `unsent`: something changed before it, so it may be tried again.
    case sent, refused, unsent
    /// Only these places were written, and the others were left.
    case partial(DictionaryCorrectionReplacementPlan)
}

@MainActor
protocol DictionaryCorrectionEditor: AnyObject {
    var secondsSinceLastInput: TimeInterval { get }
    var keysPressed: Int? { get }
    var endsWithModifier: Bool { get }
    func snapshot() -> DictionaryCorrectionSnapshot
    func replace(_ plan: DictionaryCorrectionReplacementPlan, selection: NSRange) -> Bool
    /// A field that types over each place tells how far it came. nil: it takes the whole text with `replace`.
    func type(_ plan: DictionaryCorrectionReplacementPlan, before: NSRange) -> DictionaryCorrectionWrite?
}

extension DictionaryCorrectionEditor {
    var secondsSinceLastInput: TimeInterval { .infinity }
    var keysPressed: Int? { nil }
    var endsWithModifier: Bool { false }
    func type(_ plan: DictionaryCorrectionReplacementPlan, before: NSRange) -> DictionaryCorrectionWrite? { nil }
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
    /// The dictated words behind a part of the field. A word typed beside them can have taken over their space.
    func originalWords(for range: NSRange) -> NSRange? {
        guard let found = self.originalRange(for: range) else { return nil }
        let text = self.originalText as NSString, words = text.substring(with: found).trimmingCharacters(in: .whitespaces)
        return words.isEmpty ? nil : text.range(of: words, options: .literal, range: found)
    }

    /// A second edit may touch only one word of a name that replaced a single spoken span.
    /// Only the complete, unchanged spelling at that same origin can identify the rest of the name.
    func revisedPhrase(_ phrase: String, original: NSRange, editing range: NSRange, heard: String, replacement: String) -> String? {
        guard phrase.contains(where: \.isWhitespace), phrase.utf16.count > range.length,
              heard.utf16.count == range.length else { return nil }
        let scope = NSRange(location: 0, length: phrase.utf16.count)
        for part in DictionaryCorrectionReplacementPlan.exactTermRanges(of: heard, in: phrase, scope: scope) {
            let whole = NSRange(location: range.location - part.location, length: scope.length)
            guard whole.location >= 0, DictionaryCorrectionReplacementPlan.isValid(whole, in: self.text),
                  (self.text as NSString).substring(with: whole).utf16.elementsEqual(phrase.utf16),
                  self.originalWords(for: whole) == original else { continue }
            return (phrase as NSString).replacingCharacters(in: part, with: replacement)
        }
        return nil
    }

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

    /// What a person did between two reads, and the letters of the dictation that were selected for it.
    /// Typing goes over the last selection or to the last caret. A paste can keep the first selected letters or bring
    /// all of them again, and the smallest difference of the two texts does not show that.
    static func edit(from before: String, to text: String, at last: NSRange?, endingAt selection: NSRange?, within scope: NSRange?,
                     isEvent: Bool) -> (change: AutomaticDictionaryTextChange?, selected: NSRange?) {
        var change = AutomaticDictionaryCorrectionDetector.textChange(before: before, after: text,
            endingAt: selection.flatMap { $0.length == 0 ? $0.location : nil })
        if selection == nil, let cut = change?.newRange, cut.length == 0, cut.location > 0, (text as NSString).character(at: cut.location - 1) == 32 {
            // " sharp" has gone after "C", not "sharp " before "and".
            change = AutomaticDictionaryCorrectionDetector.textChange(before: before, after: text, endingAt: cut.location - 1)
        }
        guard let last, last.length <= 320, let scope, last.location >= scope.location, NSMaxRange(last) <= NSMaxRange(scope) else { return (change, nil) }
        let typed = NSRange(location: last.location, length: last.length + text.utf16.count - before.utf16.count)
        guard typed.length >= 0, change != nil || isEvent && selection != nil, selection.map({ $0 == .init(location: NSMaxRange(typed), length: 0) }) ?? true,
              ((before as NSString).replacingCharacters(in: last, with: (text as NSString).substring(with: typed)) as NSString).isEqual(to: text)
        else { return (change, nil) }
        return (change.map { _ in .init(oldRange: last, newRange: typed) },
                last.length > 0 ? .init(location: last.location - scope.location, length: last.length) : nil)
    }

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
        guard change.oldRange.length == 0, change.newRange.length > 0,
              let candidate, NSMaxRange(candidate) == start - 1, start > 0,
              string.character(at: NSMaxRange(change.newRange) - 1) == 32, string.character(at: start - 1) == 32 else { return change }
        return .init(oldRange: NSRange(location: start - 1, length: 0), newRange: NSRange(location: start - 1, length: change.newRange.length))
    }

    /// One read can bring the last letters of a word together with what was typed after it, such as "na. Next".
    /// A sign before another letter belongs to a name: "Node.js", "R&D". "C#" and "C++" end with theirs.
    static func separate(_ change: AutomaticDictionaryTextChange, in text: String, candidate: NSRange?)
        -> (word: AutomaticDictionaryTextChange, rest: AutomaticDictionaryTextChange)? {
        guard let added = Range(change.newRange, in: text).map({ text[$0] }) else { return nil }
        func isLetter(_ index: String.Index) -> Bool { index < added.endIndex && (added[index].isLetter || added[index].isNumber) }
        let end = added.indices.first { !isLetter($0) && !"+#".contains(added[$0]) && !(".&'’-_".contains(added[$0]) && isLetter(added.index(after: $0))) }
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
        return part.contains(where: \.isWhitespace) && !part.contains { $0 == "." || AutomaticDictionaryCorrectionDetector.endsWord($0) }
    }

    /// macOS makes ". " of two spaces. This dot ends the sentence, it does not go on as in "Node.js". A space deleted in front of
    /// a full stop looks the same, but the text gets shorter.
    static func isFullStop(in text: String, before: String, typedUpTo end: Int?) -> Bool {
        let text = text as NSString, before = before as NSString
        guard let end, end > 0, end <= before.length, before.length < text.length else { return false }
        return before.character(at: end - 1) == 32 && text.character(at: end - 1) == 46 && text.character(at: end) == 32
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
    static func undoLeft(_ places: [DictionaryCorrectionPlace], value: String, hasExactCaret: Bool = true, read: () -> DictionaryCorrectionSnapshot,
                         write: (Self, NSRange, NSRange) -> DictionaryCorrectionWrite, pause: () -> Void = {}) -> Bool? {
        let snapshot = read()
        guard snapshot.focused, !snapshot.secure, let current = snapshot.value, let selection = snapshot.selection else { return nil }
        let undo = self.undoing(DictionaryCorrectionPlace.follow(places, from: value, to: current), in: current)
        guard let plan = undo.plan else { return undo.isComplete }
        guard let after = plan.mappedRange(selection) ?? (hasExactCaret ? nil : selection), write(plan, selection, after) == .sent else { return nil }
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

/// A formatted web editor, such as the message field of Claude, Slack or ChatGPT.
nonisolated struct DictionaryCorrectionRichField {
    var canWrite: () -> Bool = { true }
    let read: () -> DictionaryCorrectionSnapshot
    /// The text at the editor's own offsets, read without moving the caret.
    let string: (NSRange) -> String?
    let selected: () -> String?
    let select: (NSRange) -> Bool
    let type: (String) -> Bool
    var pause: () -> Void = {}
    /// Seconds since the write began.
    var elapsed: () -> TimeInterval = { 0 }
}

nonisolated extension DictionaryCorrectionReplacementPlan {
    /// With 10 ms between them a visible window needs a few, and one second is the most a slow one gets.
    private static let richFieldReads = 100
    /// The next dictation waits for the same queue, so a slow program ends the write.
    private static let richFieldSeconds: TimeInterval = 3

    /// Only these places, when the others were left.
    private func part(_ indices: [Int]) -> Self {
        let text = NSMutableString(string: self.sourceText)
        let ranges = indices.map { self.ranges[$0] }, replacements = indices.map { self.replacements[$0] }
        for (range, word) in zip(ranges, replacements).reversed() { text.replaceCharacters(in: range, with: word) }
        return Self(source: self.sourceText, ranges: ranges, replacements: replacements, text: text as String)
    }

    /// A whole new text would erase the formatting, and Chromium ignores `AXSelectedText`. So each word is selected,
    /// checked and typed over, like the person did it. The last word goes first and leaves the others in their places.
    /// Nobody can press a key unnoticed: every step asks again, and the first doubt ends the write.
    func typeOnce(before: NSRange, field: DictionaryCorrectionRichField) -> DictionaryCorrectionWrite {
        // One key event cannot carry more, and a sign can open a menu of the editor.
        guard self.replacements.allSatisfy({ $0.utf16.count <= 100 && $0.first.map { $0.isLetter || $0.isNumber } == true && !$0.contains(where: \.isNewline) }),
              let places = self.placesInRichField(string: { field.elapsed() < Self.richFieldSeconds ? field.string($0) : nil }) else { return .refused }
        let initial = field.read()
        guard initial.focused, !initial.secure, self.isCurrent(in: initial.value), initial.selection == before, field.canWrite() else { return .unsent }
        // The end of a paragraph is for Chromium the start of the next one. Such a selection takes the break along,
        // the field does not tell, and typing would join the two paragraphs. The person keeps those words.
        let source = self.sourceText as NSString
        let safe = self.ranges.indices.filter { index in
            let end = NSMaxRange(self.ranges[index])
            return end == source.length || source.substring(with: source.rangeOfComposedCharacterSequence(at: end)).first?.isNewline != true
        }
        guard safe.allSatisfy({ Self.project(before, replacing: places[$0], withLength: places[$0].length) != nil }) else { return .unsent }
        /// Where the person's caret belongs, and where our last step left it.
        var caret = before, own = before
        var done: [Int] = []
        let written = NSMutableString(string: self.sourceText)
        func result(_ nothing: DictionaryCorrectionWrite) -> DictionaryCorrectionWrite {
            done.isEmpty ? nothing : done.count == self.ranges.count ? .sent : .partial(self.part(done.reversed()))
        }
        for index in safe.reversed() {
            let place = places[index], word = self.replacements[index], old = written as String
            let heard = source.substring(with: self.ranges[index])
            func shows(_ snapshot: DictionaryCorrectionSnapshot) -> Bool {
                snapshot.focused && !snapshot.secure && snapshot.value?.utf16.elementsEqual((written as String).utf16) == true
            }
            /// The person's next key would erase a word we left selected. The field may also report our selection only
            /// later, so an unchanged caret is set again: requests to one program are carried out in order.
            func giveUp(_ nothing: DictionaryCorrectionWrite, isTyped: Bool = false) -> DictionaryCorrectionWrite {
                let limit = field.elapsed() + 1
                var isAnswered = false
                for _ in 0..<30 where field.elapsed() < limit {
                    let snapshot = field.read()
                    if snapshot.isAnswered {
                        isAnswered = true
                        guard snapshot.selection == place || snapshot.selection == own && snapshot.focused else { break }
                        if field.select(caret) { break }
                    }
                    field.pause()
                }
                if !isAnswered, !isTyped { _ = field.select(caret) }
                return result(nothing)
            }
            guard field.select(place) else { return giveUp(.refused) }
            var isSelected = false
            for _ in 0..<Self.richFieldReads where field.elapsed() < Self.richFieldSeconds {
                let snapshot = field.read()
                guard field.canWrite() else { return giveUp(.unsent) }
                if snapshot.isAnswered {
                    guard shows(snapshot), snapshot.selection == place || snapshot.selection == own else { return giveUp(.unsent) }
                    isSelected = snapshot.selection == place && field.selected()?.utf16.elementsEqual(heard.utf16) == true
                }
                if isSelected { break }
                field.pause()
            }
            guard isSelected else { return giveUp(.refused) }
            guard field.canWrite() else { return giveUp(.unsent) }
            guard field.type(word) else { return giveUp(.refused) }
            written.replaceCharacters(in: self.ranges[index], with: word)
            let end = NSRange(location: place.location + word.utf16.count, length: 0)
            var isChanged = false, isAtEnd = false
            for _ in 0..<Self.richFieldReads where field.elapsed() < Self.richFieldSeconds {
                let snapshot = field.read()
                if snapshot.isAnswered, let value = snapshot.value {
                    isChanged = !value.utf16.elementsEqual(old.utf16)
                    isAtEnd = shows(snapshot) && snapshot.selection == end
                }
                // A key after our word is an edit of the person, and the tracker tells the two apart.
                if isAtEnd || isChanged && !field.canWrite() { break }
                field.pause()
            }
            guard isChanged else { return giveUp(.refused, isTyped: true) }
            done.append(index)
            // Typing leaves the caret behind the word. Any other place is the person's own.
            guard isAtEnd, let mapped = Self.project(caret, replacing: place, withLength: word.utf16.count) else { break }
            caret = mapped
            own = end
            if index == safe.first || !field.canWrite() {
                _ = field.select(caret)
                break
            }
        }
        return result(.refused)
    }

    // swiftlint:disable discouraged_optional_collection
    /// Chromium's offsets leave out some line breaks of the value it reports, how many depends on empty paragraphs.
    /// A word counts only where it stands between the same neighbours, and in one place alone.
    private func placesInRichField(string: (NSRange) -> String?) -> [NSRange]? {
        let source = self.sourceText as NSString
        var places: [NSRange] = []
        for range in self.ranges {
            let line = source.lineRange(for: range), start = max(line.location, range.location - 24)
            var context = NSRange(location: start, length: min(NSMaxRange(line), NSMaxRange(range) + 24) - start)
            // The break itself is what the offsets disagree about, and half an emoji cannot be read.
            while NSMaxRange(context) > NSMaxRange(range), !Self.isValid(context, in: self.sourceText) ||
                source.substring(with: context).last?.isNewline == true { context.length -= 1 }
            while context.location < range.location, !Self.isValid(context, in: self.sourceText) {
                context.location += 1
                context.length -= 1
            }
            guard Self.isValid(context, in: self.sourceText) else { return nil }
            let wanted = source.substring(with: context), breaks = source.substring(to: range.location).filter(\.isNewline).count
            guard breaks <= 200 else { return nil }
            let found = (-breaks...breaks).filter { shift in
                context.location + shift >= 0 &&
                    string(.init(location: context.location + shift, length: context.length))?.utf16.elementsEqual(wanted.utf16) == true
            }
            guard found.count == 1, let shift = found.first else { return nil }
            places.append(.init(location: range.location + shift, length: range.length))
        }
        return places
    }
    // swiftlint:enable discouraged_optional_collection
}
