import AppKit
import SwiftUI

/// The term that the last correction on a page can teach the dictionary. The page keeps one, so corrected paragraphs
/// do not collect lines.
struct TranscriptCorrectionStatus {
    /// The `CorrectableTranscriptText` it belongs to.
    let identity: String
    let candidate: AutomaticDictionaryCorrectionCandidate
    let profile = PrivateProfileStorage.current
}

/// Text corrected in place: point at a word or drag over a phrase, type, press Return.
/// Meetings and file transcripts show their text with it. The owner says when it may be corrected and stores the result.
struct CorrectableTranscriptText: View {
    let text: String
    /// Names the text, not its wording. An open field closes when another text takes its place.
    let identity: String
    /// A whole document scrolls by itself, so only its visible part is laid out.
    var documentID: UUID?
    var lineSpacing: CGFloat = 5
    var isEnabled = true
    /// False while the owner is busy: an open field keeps its draft and only saving waits.
    var savingEnabled = true
    /// The owner's context menu opens over the text and asks for a word with a new `editRequest`.
    var usesOwnerMenu = false
    var editRequest = 0
    /// False where typed words can be personal data that the text will hide.
    var teachesDictionary = true
    /// Nil where the sound of the text was not kept.
    var sound: TranscriptSound?
    @Binding var status: TranscriptCorrectionStatus?
    /// A page of paragraphs shows `TranscriptCorrectionOffer` among their buttons instead, so no text moves for it.
    var showsOffer = true
    var onBegin: () -> Bool = { true }
    var onEnd: () -> Void = {}
    /// Only a refusal that actually reopened the original field can claim the page again.
    var onReopen: () -> Void = {}
    /// Tells of refused words whose field is gone: the reader has turned the page or corrects the next words already.
    /// Without it they are told below the text.
    var onLoseDraft: ((String) -> Void)?
    /// Stores a correction and answers nil, or tells why it was refused.
    let save: (DictionaryInlineTextEdit, String) async -> String?

    @Environment(\.theme) private var theme
    @State private var isEditing = false
    /// Why the words in the field were refused.
    @State private var refusal: String?

    var body: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) {
            if let documentID = self.documentID {
                FileTranscriptTextView(entryID: documentID, text: self.text, words: self.words)
            } else {
                self.words.frame(maxWidth: .infinity, alignment: .leading)
            }
            if let refusal = self.refusal {
                TranscriptCorrectionStatusLine(error: refusal) {}
            } else if self.showsOffer {
                TranscriptCorrectionOffer(identity: self.identity, status: self.$status)
            }
        }
        // The field is higher than a line of text and reaches out of the first and the last one.
        .background { if self.isEditing { DictationTextTarget().padding(-8) } }
        .onChange(of: self.identity) { _, _ in self.refusal = nil }
    }

    private var words: DictionarySelectableTranscript {
        var words = DictionarySelectableTranscript(text: self.attributedText, onCorrect: nil).themed(self.theme)
        words.inlineEditingEnabled = self.isEnabled
        words.savingEnabled = self.savingEnabled
        words.usesOwnerMenu = self.usesOwnerMenu
        words.editRequest = self.editRequest
        words.sound = self.sound
        words.interactionIdentity = self.identity
        words.onBeginEdit = { _ in
            guard self.onBegin() else { return false }
            self.status = nil
            self.refusal = nil
            self.isEditing = true
            return true
        }
        words.onEndEdit = {
            self.isEditing = false
            self.refusal = nil
            self.onEnd()
        }
        words.onSave = { edit, replacement in await self.store(edit, replacement: replacement) }
        words.onRefuse = { reason, lostWords in
            if lostWords == nil { self.onReopen() }
            self.tell(reason, lostWords: lostWords)
        }
        return words
    }

    private var attributedText: NSAttributedString {
        let font = self.theme.typography.nativeBodyFont
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = self.lineSpacing
        // SwiftUI rounds a line up. The same height keeps the text in place when it replaces a read-only Text.
        paragraph.minimumLineHeight = ceil(font.ascender) + ceil(-font.descender) + ceil(font.leading)
        return NSAttributedString(string: self.text, attributes: [
            .font: font,
            .foregroundColor: NSColor(self.theme.palette.primaryText),
            .paragraphStyle: paragraph,
        ])
    }

    /// The dictionary is offered the term as soon as the page shows it, and not again once it is stored: the correction
    /// can be undone by then.
    private func store(_ edit: DictionaryInlineTextEdit, replacement: String) async -> String? {
        self.refusal = nil
        let candidate = self.teachesDictionary ? DictionaryInlineCorrection(
            edit: edit.excerpt(), replacement: replacement,
            canonicalTerms: SettingsStore.shared.customDictionaryEntries.map(\.replacement)
        )?.candidate : nil
        self.status = candidate.map { TranscriptCorrectionStatus(identity: self.identity, candidate: $0) }
        guard let reason = await self.save(edit, replacement) else { return nil }
        if self.status?.identity == self.identity, self.status?.candidate == candidate { self.status = nil }
        return reason
    }

    private func tell(_ reason: String, lostWords: String?) {
        let message = lostWords.map { AppLocalization.format("“%@” was not saved. %@", $0, reason) } ?? reason
        if lostWords != nil, let onLoseDraft = self.onLoseDraft { onLoseDraft(message) } else { self.refusal = message }
        AccessibilityNotification.Announcement(message).post()
    }
}

/// Offers to teach the dictionary the term of the last correction of this text.
struct TranscriptCorrectionOffer: View {
    let identity: String
    @Binding var status: TranscriptCorrectionStatus?
    /// Among other buttons it is only a button: the corrected text stands right below it.
    var isAmongButtons = false

    var body: some View {
        if let status = self.status, status.identity == self.identity {
            TranscriptCorrectionStatusLine(error: nil, showsLabel: !self.isAmongButtons) {
                self.status = nil
                guard let request = DictionaryWordTrainingRequest(candidate: status.candidate, profile: status.profile) else { return }
                NotificationCenter.default.post(name: .openDictionaryWordTraining, object: request)
            }
            .fixedSize(horizontal: self.isAmongButtons, vertical: false)
        }
    }
}

/// Why a correction was refused, or that it was saved and can teach the dictionary.
struct TranscriptCorrectionStatusLine: View {
    let error: String?
    var isPreparing = false
    var showsLabel = true
    let record: () -> Void

    @Environment(\.theme) private var theme

    var body: some View {
        if let error = self.error {
            FluidWarningLabel(error)
        } else {
            HStack(spacing: 8) {
                if self.showsLabel {
                    Label(AppLocalization.text(self.isPreparing ? "Preparing pronunciation sample…" : "Correction saved"), systemImage: "checkmark.circle")
                        .foregroundStyle(self.theme.palette.secondaryText)
                    Spacer(minLength: 8)
                }
                Button("Record pronunciation", action: self.record)
                    .fluidAction(quiet: true)
                    .disabled(self.isPreparing)
            }
            .font(self.theme.typography.caption)
        }
    }
}

extension DictionarySelectableTranscript {
    /// The colors of the highlight and the field are the same wherever a text is corrected.
    func themed(_ theme: AppTheme) -> Self {
        var words = self
        words.accentColor = NSColor(theme.palette.accent)
        words.editorBackgroundColor = NSColor(theme.palette.cardBackground)
        words.editorTextColor = NSColor(theme.palette.primaryText)
        return words
    }
}
