import Foundation

/// What one correction typed over the text means: the resulting text and the term the dictionary may learn.
/// History, meetings and file transcripts share it and differ only in where the text is stored.
struct DictionaryInlineCorrection {
    let edit: DictionaryInlineTextEdit
    let replacement: String
    /// The correction repeated on every identical term outside `protectedRanges`, which the dictionary wrote. One of those
    /// is corrected in its own place alone, as the history stores it.
    let plan: DictionaryCorrectionReplacementPlan
    /// Nil when the change teaches no term, for example a removed word.
    let candidate: AutomaticDictionaryCorrectionCandidate?

    init?(edit: DictionaryInlineTextEdit, replacement: String, canonicalTerms: [String], protectedRanges: [NSRange] = []) {
        guard let singleEditText = edit.replacing(with: replacement),
              let plan = DictionaryCorrectionReplacementPlan(sourceText: edit.sourceText, range: edit.range, replacement: replacement,
                                                             scope: protectedRanges.contains(edit.range) ? edit.range : nil,
                                                             protectedRanges: protectedRanges)
        else { return nil }
        // Detect only the explicit edit. Propagated repetitions are not separate
        // user edits and must not turn one correction into an ambiguous diff.
        let detected = AutomaticDictionaryCorrectionDetector.candidate(
            before: edit.sourceText, after: singleEditText,
            insertedRange: NSRange(location: 0, length: (edit.sourceText as NSString).length),
            knownCanonicalTerms: canonicalTerms
        )
        let explicit = Self.explicitCandidate(for: edit, replacement: replacement)
        let selectedPhrase = DictionaryInlineTextEdit.wordRanges(in: edit.heardText).count > 1 ||
            DictionaryInlineTextEdit.wordRanges(in: replacement).count > 1
        let proposed = selectedPhrase ? explicit : (detected ?? explicit)
        self.edit = edit
        self.replacement = replacement
        self.plan = plan
        self.candidate = AutomaticDictionaryCorrectionDetector.confirmedCandidate(proposed, in: plan) ??
            AutomaticDictionaryCorrectionDetector.confirmedCandidate(explicit, in: plan)
    }

    /// The selected words and what was written over them, without guessing a smaller change inside.
    static func explicitCandidate(for edit: DictionaryInlineTextEdit, replacement: String) -> AutomaticDictionaryCorrectionCandidate? {
        guard let heard = DictionaryCorrectionEditPolicy.acousticSpelling(edit.heardText),
              DictionaryCorrectionEditPolicy.isTerm(replacement),
              replacement != edit.heardText || DictionaryInlineTextEdit.wordRanges(in: replacement).count > 1 else { return nil }
        return AutomaticDictionaryCorrectionCandidate(
            heardText: heard, correctedText: replacement,
            sourceUTF16Range: edit.range
        )
    }
}
