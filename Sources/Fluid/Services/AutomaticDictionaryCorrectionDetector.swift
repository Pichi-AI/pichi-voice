import Foundation

struct AutomaticDictionaryCorrectionCandidate: Equatable, Identifiable {
    let id = UUID()
    let heardText: String
    let correctedText: String
    var sourceUTF16Range: NSRange?
    var trainingExample: DictionaryCorrectionExample?
    var audioEvidence: DictionaryLearningAudioEvidence?
    var negativeCorrection: DictionaryNegativeCorrection?
    /// Identity of the original edited occurrence, independent of changing text offsets.
    var observationID: String?
    /// Small words the person added in front of the name. Only the history of this place needs them.
    var addedStart = ""

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.heardText == rhs.heardText && lhs.correctedText == rhs.correctedText
            && lhs.sourceUTF16Range == rhs.sourceUTF16Range
    }
}

struct AutomaticDictionaryTextChange: Equatable {
    let oldRange: NSRange
    let newRange: NSRange
}

enum AutomaticDictionaryCorrectionDetector {
    static func confirmedCandidate(_ candidate: AutomaticDictionaryCorrectionCandidate?,
                                   in plan: DictionaryCorrectionReplacementPlan) -> AutomaticDictionaryCorrectionCandidate? {
        guard let candidate, let range = candidate.sourceUTF16Range, let mapped = plan.mappedRange(range),
              DictionaryCorrectionReplacementPlan.isValid(mapped, in: plan.text),
              (plan.text as NSString).substring(with: mapped) == candidate.correctedText else { return nil }
        return candidate
    }

    private static let edgeCharacters = CharacterSet.whitespacesAndNewlines.union(
        CharacterSet(charactersIn: ".,!?;:\"“”‘’()[]{}«»„‹›…\u{2013}\u{2014}*_`\u{200D}\u{FE0F}")
    ).union(CharacterSet(charactersIn: "\u{2600}"..."\u{27BF}")).union(CharacterSet(charactersIn: "\u{1F000}"..."\u{1FAFF}"))
    private static let boundaryCharacters = CharacterSet.whitespacesAndNewlines.union(
        CharacterSet(charactersIn: ",!?;:\"“”()[]{}<>«»„‹›…\u{2013}\u{2014}")
    )
    private static let maxCandidateLength = 80
    private static let maxCombinedLength = 160

    static func textChange(before: String, after: String) -> AutomaticDictionaryTextChange? {
        guard !before.utf16.elementsEqual(after.utf16) else { return nil }

        let oldText = before as NSString
        let newText = after as NSString
        let sharedLength = min(oldText.length, newText.length)
        var prefixLength = oldText.commonPrefix(with: after, options: .literal).utf16.count
        if prefixLength > 0, prefixLength < sharedLength,
           (0xDC00...0xDFFF).contains(oldText.character(at: prefixLength)) { prefixLength -= 1 }

        var suffixLength = 0
        let oldRemaining = oldText.length - prefixLength
        let newRemaining = newText.length - prefixLength
        while suffixLength < min(oldRemaining, newRemaining),
              oldText.character(at: oldText.length - suffixLength - 1) ==
              newText.character(at: newText.length - suffixLength - 1)
        {
            suffixLength += 1
        }

        if suffixLength > 0, (0xDC00...0xDFFF).contains(oldText.character(at: oldText.length - suffixLength)) {
            suffixLength -= 1
        }
        return AutomaticDictionaryTextChange(
            oldRange: NSRange(
                location: prefixLength,
                length: oldText.length - prefixLength - suffixLength
            ),
            newRange: NSRange(
                location: prefixLength,
                length: newText.length - prefixLength - suffixLength
            )
        )
    }

    /// The same diff can lie in several places. With the first "JS" gone from "Node JS and Node JS" the text lost either
    /// " JS" before "and" or "JS " after "Node ". `end` is where the person typed last.
    static func textChange(before: String, after: String, endingAt end: Int?) -> AutomaticDictionaryTextChange? {
        let change = self.textChange(before: before, after: after)
        guard let change, let end, change.oldRange.length == 0 || change.newRange.length == 0 else { return change }
        let isInsertion = change.oldRange.length == 0, steps = NSMaxRange(change.newRange) - end
        let source = (isInsertion ? after : before) as NSString, moved = isInsertion ? change.newRange : change.oldRange
        guard steps > 0, steps <= moved.location, (1...steps).allSatisfy({
            source.character(at: moved.location - $0) == source.character(at: NSMaxRange(moved) - $0)
        }) else { return change }
        return .init(oldRange: .init(location: change.oldRange.location - steps, length: change.oldRange.length),
                     newRange: .init(location: change.newRange.location - steps, length: change.newRange.length))
    }

    static func isChangeInsideInsertedRange(
        _ change: AutomaticDictionaryTextChange,
        insertedRange: NSRange,
        allowsInsertionAtEnd: Bool = false
    ) -> Bool {
        guard insertedRange.location != NSNotFound, insertedRange.length > 0 else { return false }
        let insertedEnd = NSMaxRange(insertedRange)

        if change.oldRange.length == 0 {
            return change.oldRange.location >= insertedRange.location &&
                (
                    change.oldRange.location < insertedEnd ||
                        (allowsInsertionAtEnd && change.oldRange.location == insertedEnd)
                )
        }

        return change.oldRange.location >= insertedRange.location &&
            NSMaxRange(change.oldRange) <= insertedEnd
    }

    static func candidate(
        before: String,
        after: String,
        insertedRange: NSRange,
        allowsInsertionAtEnd: Bool = false,
        knownCanonicalTerms: [String] = [],
        allowsAddedWords: Bool = false,
        endingAt end: Int? = nil,
        isTypedOn: Bool = false
    ) -> AutomaticDictionaryCorrectionCandidate? {
        guard let change = self.textChange(before: before, after: after, endingAt: end),
              self.isChangeInsideInsertedRange(
                  change,
                  insertedRange: insertedRange,
                  allowsInsertionAtEnd: allowsInsertionAtEnd
              )
        else {
            return nil
        }

        let oldTokenRange = self.expandedTokenRange(in: before, around: change.oldRange)
        let newTokenRange = self.expandedTokenRange(in: after, around: change.newRange)
        guard oldTokenRange.location >= insertedRange.location,
              NSMaxRange(oldTokenRange) <= NSMaxRange(insertedRange)
        else {
            return nil
        }

        var sourceRange = oldTokenRange
        let spoken = (before as NSString).substring(with: oldTokenRange), typed = (after as NSString).substring(with: newTokenRange)
        var heard = self.cleanedCandidate(spoken)
        let written = self.cleanedCandidate(typed)
        var corrected = allowsAddedWords ? written : DictionarySoundalike.name(in: written, heard: heard, isTypedOn: isTypedOn)
        // ".env" and ".NET" begin with a dot. Without it they would be learned as other names.
        guard !typed.contains("." + corrected) || spoken.contains("." + heard) else { return nil }
        let knownRanges = self.canonicalTermRanges(
            in: after, change: change, insertedRange: insertedRange, terms: knownCanonicalTerms
        )
        guard knownRanges.count <= 1,
              self.isValidCandidate(heard), self.isValidCandidate(corrected),
              self.isMeaningfulCorrection(heard: heard, corrected: corrected),
              DictionaryCorrectionEditPolicy.allows(heard: heard,
                  corrected: corrected,
                  inSavedCompound: knownRanges.first.map { $0.length > corrected.utf16.count } == true,
                  addedWords: allowsAddedWords),
              heard != corrected, heard.count + corrected.count <= self.maxCombinedLength else { return nil }
        // The audio/approval range must describe the spelling, excluding sentence
        // punctuation trimmed from heardText. History follows this exact span.
        sourceRange = (before as NSString).range(of: heard, options: .literal, range: oldTokenRange)

        // A spelling repair may leave part of a saved compound term unchanged.
        // Keep that exact occurrence together, including its original audio range.
        if let range = knownRanges.first {
            let originalRange = NSRange(
                location: range.location,
                length: range.length - change.newRange.length + change.oldRange.length
            )
            guard originalRange.location >= insertedRange.location,
                  NSMaxRange(originalRange) <= NSMaxRange(insertedRange),
                  originalRange.location <= change.oldRange.location,
                  NSMaxRange(originalRange) >= NSMaxRange(change.oldRange)
            else { return nil }
            heard = (before as NSString).substring(with: originalRange)
            corrected = (after as NSString).substring(with: range)
            guard self.isValidCandidate(heard), self.isValidCandidate(corrected),
                  self.isMeaningfulCorrection(heard: heard, corrected: corrected),
                  DictionaryCorrectionEditPolicy.allows(heard: heard, corrected: corrected, inSavedCompound: true),
                  heard.count + corrected.count <= self.maxCombinedLength
            else { return nil }
            sourceRange = originalRange
        }

        return AutomaticDictionaryCorrectionCandidate(
            heardText: heard,
            correctedText: corrected,
            sourceUTF16Range: NSRange(location: sourceRange.location - insertedRange.location, length: sourceRange.length),
            addedStart: written.range(of: corrected).map { String(written[..<$0.lowerBound]) } ?? ""
        )
    }

    /// True once the person has finished the corrected name and written whole words after it.
    static func isNameFinished(before: String, after: String, endingAt end: Int?) -> Bool {
        guard let change = self.textChange(before: before, after: after, endingAt: end) else { return false }
        let heard = self.cleanedCandidate((before as NSString).substring(with: self.expandedTokenRange(in: before, around: change.oldRange)))
        let typed = (after as NSString).substring(with: self.expandedTokenRange(in: after, around: change.newRange))
        guard let space = typed.lastIndex(where: \.isWhitespace) else { return false }
        let words = self.cleanedCandidate(String(typed[..<space])), name = DictionarySoundalike.name(in: words, heard: heard)
        // As long as nothing sounds like the heard text, the name can still be on its way: "von der" for "von der Leyen".
        return name != words && DictionarySoundalike.matches(heard, name)
    }

    static func refusal(before: String, after: String, insertedRange: NSRange, knownCanonicalTerms: [String], endingAt end: Int? = nil) -> String {
        guard let change = self.textChange(before: before, after: after, endingAt: end) else { return "unchanged" }
        if !self.isChangeInsideInsertedRange(change, insertedRange: insertedRange, allowsInsertionAtEnd: true) { return "outside_dictation" }
        let old = self.cleanedCandidate((before as NSString).substring(with: self.expandedTokenRange(in: before, around: change.oldRange)))
        let new = self.cleanedCandidate((after as NSString).substring(with: self.expandedTokenRange(in: after, around: change.newRange)))
        if old.isEmpty || new.isEmpty { return "addition_or_deletion" }
        if old.filter(\.isNumber) != new.filter(\.isNumber) { return "number" }
        if !self.isValidCandidate(old) || !self.isValidCandidate(new) { return "invalid_term" }
        if !self.isMeaningfulCorrection(heard: old, corrected: new) { return "punctuation_or_short" }
        if self.canonicalTermRanges(in: after, change: change, insertedRange: insertedRange, terms: knownCanonicalTerms).count > 1 {
            return "ambiguous_compound"
        }
        if !DictionaryCorrectionEditPolicy.allows(heard: old, corrected: new) { return "rewrite_or_inflection" }
        return "unmapped_source"
    }

    private static func canonicalTermRanges(
        in text: String,
        change: AutomaticDictionaryTextChange,
        insertedRange: NSRange,
        terms: [String]
    ) -> [NSRange] {
        let text = text as NSString
        let newInsertedEnd = NSMaxRange(insertedRange) + change.newRange.length - change.oldRange.length
        guard insertedRange.location >= 0, newInsertedEnd >= insertedRange.location,
              newInsertedEnd <= text.length else { return [] }
        var ranges: [NSRange] = []
        for term in Set(terms) where self.isValidCandidate(term) {
            // Only occurrences touching the edit can qualify. Keep this main-actor
            // work bounded even when a large editor field repeats a saved name.
            let contextLength = (term as NSString).length
            let searchStart = max(insertedRange.location, change.newRange.location - contextLength)
            let searchEnd = min(newInsertedEnd, NSMaxRange(change.newRange) + contextLength)
            var searchRange = NSRange(location: searchStart, length: searchEnd - searchStart)
            while searchRange.length > 0 {
                let range = text.range(of: term, options: .caseInsensitive, range: searchRange)
                guard range.location != NSNotFound else { break }
                let end = NSMaxRange(range)
                if range.location <= change.newRange.location, end >= NSMaxRange(change.newRange),
                   range.location == 0 || !self.isTermCharacter(text.character(at: range.location - 1)),
                   end == text.length || !self.isTermCharacter(text.character(at: end)),
                   !ranges.contains(range)
                {
                    ranges.append(range)
                    if ranges.count > 1 { return ranges }
                }
                let next = range.location + 1
                searchRange = NSRange(location: next, length: searchEnd - next)
            }
        }
        return ranges
    }

    private static func isTermCharacter(_ character: unichar) -> Bool {
        guard let scalar = Unicode.Scalar(character) else { return true }
        return CharacterSet.alphanumerics.contains(scalar) || CharacterSet.nonBaseCharacters.contains(scalar)
            || CharacterSet(charactersIn: "'-’").contains(scalar)
    }

    static func isWordContinuationAtInsertedRangeEnd(
        _ change: AutomaticDictionaryTextChange,
        after: String,
        insertedRange: NSRange
    ) -> Bool {
        guard change.oldRange.length == 0,
              change.oldRange.location == NSMaxRange(insertedRange),
              NSMaxRange(change.newRange) <= (after as NSString).length
        else { return false }
        let insertedText = (after as NSString).substring(with: change.newRange)
        return !insertedText.isEmpty && insertedText.unicodeScalars.allSatisfy {
            !self.boundaryCharacters.contains($0)
        }
    }

    static func correctedTokenRange(before: String, after: String, endingAt end: Int? = nil) -> NSRange? {
        guard let change = self.textChange(before: before, after: after, endingAt: end) else { return nil }
        return self.expandedTokenRange(in: after, around: change.newRange)
    }

    static func selectionTouchesCandidate(_ selection: NSRange, candidateRange: NSRange) -> Bool {
        guard selection.location != NSNotFound, candidateRange.location != NSNotFound else { return false }
        if selection.length == 0 {
            return selection.location >= candidateRange.location &&
                selection.location <= NSMaxRange(candidateRange)
        }
        return NSIntersectionRange(selection, candidateRange).length > 0
    }

    static func changeContinuesCandidate(
        _ change: AutomaticDictionaryTextChange,
        after: String,
        candidateRange: NSRange
    ) -> Bool {
        guard !after.isEmpty else { return false }
        if change.oldRange.length > 0 {
            guard NSIntersectionRange(change.oldRange, candidateRange).length == 0 else { return true }
            // One word of a name is deleted. The space beside it and the next word follow.
            let isBefore = NSMaxRange(change.oldRange) == candidateRange.location
            guard isBefore || change.oldRange.location == NSMaxRange(candidateRange) else { return false }
            return self.isEmptied(.init(location: isBefore ? NSMaxRange(change.newRange) : candidateRange.location, length: candidateRange.length), in: after)
        }

        guard change.oldRange.location >= candidateRange.location,
              change.oldRange.location <= NSMaxRange(candidateRange)
        else {
            return false
        }

        guard change.oldRange.location == NSMaxRange(candidateRange) else { return true }
        let text = after as NSString
        guard change.newRange.location != NSNotFound,
              NSMaxRange(change.newRange) <= text.length
        else {
            return false
        }
        let insertedText = text.substring(with: change.newRange)
        return insertedText.unicodeScalars.allSatisfy { !self.boundaryCharacters.contains($0) }
    }

    /// Nothing is left of the word, or only the sign that followed it.
    static func isEmptied(_ candidateRange: NSRange, in text: String) -> Bool {
        (text as NSString).substring(with: candidateRange).rangeOfCharacter(from: .alphanumerics) == nil
    }

    private static func expandedTokenRange(in text: String, around range: NSRange) -> NSRange {
        let nsText = text as NSString
        let safeLocation = max(0, min(range.location, nsText.length))
        let safeEnd = max(safeLocation, min(NSMaxRange(range), nsText.length))
        var start = safeLocation
        var end = safeEnd

        while start > 0, !self.isBoundary(nsText.character(at: start - 1)) {
            start -= 1
        }
        while end < nsText.length, !self.isBoundary(nsText.character(at: end)) {
            end += 1
        }

        return NSRange(location: start, length: end - start)
    }

    /// After a space the name can go on. Any other sign beside a word ends it.
    static func endsWord(_ character: Character) -> Bool {
        character.isNewline || !character.isWhitespace && character.unicodeScalars.allSatisfy(self.boundaryCharacters.contains)
    }

    private static func isBoundary(_ character: unichar) -> Bool {
        guard let scalar = Unicode.Scalar(character) else { return false }
        return self.boundaryCharacters.contains(scalar)
    }

    private static func cleanedCandidate(_ value: String) -> String {
        value.trimmingCharacters(in: self.edgeCharacters)
    }

    private static func isValidCandidate(_ value: String) -> Bool {
        guard !value.isEmpty,
              value.count <= self.maxCandidateLength,
              value.rangeOfCharacter(from: .alphanumerics) != nil
        else {
            return false
        }

        return DictionaryCorrectionEditPolicy.isTerm(value)
    }

    private static func isMeaningfulCorrection(heard: String, corrected: String) -> Bool {
        let heardCharacters = heard.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
        let correctedCharacters = corrected.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
        // "C++", "R&D" and "pichi.ai" are names. A comma, a hyphen or the end of a sentence changes no spelling.
        let symbolic = heard.contains { "+#&".contains($0) } || corrected.range(of: #"[+#&]|\w\.\w{2}"#, options: .regularExpression) != nil
        guard heardCharacters.count >= 2 || symbolic,
              correctedCharacters.count >= 2 || symbolic,
              heardCharacters.contains(where: { CharacterSet.letters.contains($0) }),
              correctedCharacters.contains(where: { CharacterSet.letters.contains($0) })
        else {
            return false
        }

        let heardSemantic = String(String.UnicodeScalarView(heardCharacters))
        let correctedSemantic = String(String.UnicodeScalarView(correctedCharacters))
        return heardSemantic != correctedSemantic || symbolic && heard != corrected
    }
}
