import AppKit
import SwiftUI

/// The title a person is typing, kept by a view that replaces the page around its field: a meeting goes from
/// recording through saving and transcription to its result while they type. The field of the next page takes the
/// text over. Not observed, so a keystroke redraws nothing but the field.
@MainActor
final class EditableTitleDraft {
    private var open: (id: String, text: String, title: String)?

    /// The text the field of the next page goes on with. A field nobody typed into still shows the title it opened
    /// with, so another title, such as the automatic one, ends it as it does on the same page.
    func text(for id: String, title: String) -> String? {
        guard let open = self.open, open.id == id else { return nil }
        if open.text == open.title, open.title != title { self.discard(); return nil }
        return open.text
    }

    func keep(_ text: String, for id: String, title: String) { self.open = (id, text, title) }

    func discard() { self.open = nil }

    /// The page shows this title now, or none: the draft of another one ends, as when its field loses the focus.
    func discard(unlessFor id: String?) {
        if self.open?.id != id { self.discard() }
    }
}

private struct EditableTitleDraftKey: EnvironmentKey {
    static let defaultValue: EditableTitleDraft? = nil
}

extension EnvironmentValues {
    var editableTitleDraft: EditableTitleDraft? {
        get { self[EditableTitleDraftKey.self] }
        set { self[EditableTitleDraftKey.self] = newValue }
    }
}

/// Reopens a title field with the text typed so far after the app itself closed it, by replacing the page or by
/// locking the title for a moment. Enter, Escape, a lost focus and another document end the edit for good.
/// The open field also takes dictated text, as a name field of any other app does.
struct EditableTitleDraftKeeper: ViewModifier {
    let id: String
    let title: String
    let enabled: Bool
    @Binding var editing: Bool
    @Binding var draft: String
    let focused: Bool

    @Environment(\.editableTitleDraft) private var kept
    @State private var isResumed = false

    func body(content: Content) -> some View {
        content
            .background { if self.editing { DictationTextTarget() } }
            .onChange(of: self.editing ? self.draft : nil) { _, text in
                if let text {
                    self.kept?.keep(text, for: self.id, title: self.title)
                } else if self.enabled {
                    self.kept?.discard()
                }
            }
            .onAppear(perform: self.resume)
            .onChange(of: self.enabled) { _, enabled in
                if enabled { self.resume() }
            }
            .onChange(of: self.focused) { _, focused in
                guard focused, self.isResumed else { return }
                self.isResumed = false
                // A field selects its whole text when it gets the focus, so the next key would replace it.
                Self.fieldEditor(showing: self.draft)?.moveToEndOfDocument(nil)
            }
    }

    private func resume() {
        guard self.enabled, !self.editing, let kept = self.kept, let text = kept.text(for: self.id, title: self.title) else { return }
        if let editor = NSApp.keyWindow?.firstResponder as? NSTextView, editor.isEditable, editor.string != text {
            // The person types somewhere else by now.
            return kept.discard()
        }
        self.draft = text
        self.isResumed = text != self.title
        self.editing = true
    }

    private static func fieldEditor(showing text: String) -> NSTextView? {
        NSApp.windows.lazy.compactMap { $0.firstResponder as? NSTextView }.first { $0.isFieldEditor && $0.string == text }
    }
}
