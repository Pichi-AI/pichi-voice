import AppKit
import SwiftUI

/// The title a person is typing, kept by a view that replaces the page around its field: a meeting goes from
/// recording through saving and transcription to its result while they type. The field of the next page takes the
/// text over. Not observed, so a keystroke redraws nothing but the field.
@MainActor
final class EditableTitleDraft {
    private var open: (id: String, text: String, isTyped: Bool)?
    private weak var window: NSWindow?
    private weak var editor: NSTextView?

    func didFocus(_ editor: NSTextView) {
        self.window = editor.window
        self.editor = editor
    }

    var hasAnotherEditor: Bool {
        guard let current = self.window?.firstResponder as? NSTextView else { return false }
        return current.isEditable && current !== self.editor
    }

    static func changedTitle(_ draft: String, original: String) -> String? {
        let value = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty || value == original ? nil : value
    }

    static func singleLine(_ text: String) -> String {
        guard text.contains(where: { $0.isNewline || $0 == "\t" }) else { return text }
        return text.split(omittingEmptySubsequences: false, whereSeparator: { $0.isNewline || $0 == "\t" }).joined(separator: " ")
    }

    func field(for id: String) -> (text: String, isTyped: Bool)? {
        self.open.flatMap { $0.id == id ? ($0.text, $0.isTyped) : nil }
    }

    func keep(_ text: String, for id: String, isTyped: Bool) { self.open = (id, text, isTyped) }

    func discard() {
        self.open = nil
        self.window = nil
        self.editor = nil
    }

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

    @Environment(\.editableTitleDraft) private var kept

    func body(content: Content) -> some View {
        content
            .background { if self.editing { DictationTextTarget() } }
            .onChange(of: self.editing ? self.draft : nil) { _, text in
                if let text {
                    self.kept?.keep(text, for: self.id, isTyped: text != self.title)
                } else if self.enabled {
                    self.kept?.discard()
                }
            }
            .onAppear(perform: self.resume)
            .onChange(of: self.title) { old, title in
                // The title changed on the open page, as when the one written from the transcript arrives. What was
                // typed stays. A field nobody typed into goes on with the new title, selected for the first key.
                guard self.kept != nil, self.editing, self.draft == old else { return }
                self.draft = title
            }
            .onChange(of: self.enabled) { _, enabled in
                if enabled { self.resume() }
            }
    }

    private func resume() {
        guard self.enabled, !self.editing, let kept = self.kept, let field = kept.field(for: self.id) else { return }
        if kept.hasAnotherEditor { return kept.discard() }
        // A field nobody typed into goes on with the title of this page, which may be the automatic one by now.
        self.draft = field.isTyped ? field.text : self.title
        self.editing = true
    }
}

/// Meeting pages replace one another while a rename is open. Give each page
/// its own text view and selection. The shared field editor of NSWindow can
/// outlive the previous SwiftUI page and be detached during text completion.
struct MeetingTitleInput: NSViewRepresentable {
    @Binding var text: String
    let owner: EditableTitleDraft
    let resumed: Bool
    let submit: () -> Void
    let cancel: () -> Void
    @Environment(\.theme) private var theme

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        let editor = Editor()
        editor.isRichText = false
        editor.allowsUndo = true
        editor.drawsBackground = false
        editor.isVerticallyResizable = false
        editor.isHorizontallyResizable = true
        editor.autoresizingMask = [.height]
        editor.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        editor.textContainer?.widthTracksTextView = false
        editor.textContainer?.containerSize = editor.maxSize
        editor.textContainer?.lineFragmentPadding = 0
        editor.textContainerInset = NSSize(width: 0, height: 2)
        editor.font = .fluidFont(ofSize: FluidTypography.pointSize(for: .largeTitle), weight: .medium, design: .serif)
        editor.delegate = editor
        editor.string = self.text
        editor.resumed = self.resumed
        scroll.documentView = editor
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let editor = scroll.documentView as? Editor else { return }
        editor.input = self
        editor.textColor = NSColor(self.theme.palette.primaryText)
        editor.insertionPointColor = NSColor(self.theme.palette.primaryText)
        guard !editor.hasMarkedText(), editor.string != self.text else { return }
        editor.history.removeAllActions()
        editor.string = self.text
        editor.selectAll(nil)
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: ()) {
        guard let editor = scroll.documentView as? Editor else { return }
        editor.input = nil
        editor.delegate = nil
        editor.history.removeAllActions()
    }

    private final class Editor: NSTextView, NSTextViewDelegate {
        var input: MeetingTitleInput?
        var resumed = false
        let history = UndoManager()

        func undoManager(for _: NSTextView) -> UndoManager? { self.history }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            Task { @MainActor [weak self, weak window, weak original = window.firstResponder] in
                guard let self, let window, let input = self.input, self.window === window else { return }
                if let current = window.firstResponder as? NSTextView, current.isEditable,
                   current !== self, current !== original {
                    return input.cancel()
                }
                guard window.firstResponder === self || window.makeFirstResponder(self) else { return input.cancel() }
                input.owner.didFocus(self)
                if self.resumed { self.moveToEndOfDocument(nil) } else { self.selectAll(nil) }
            }
        }

        override func resignFirstResponder() -> Bool {
            guard super.resignFirstResponder() else { return false }
            // Dismantling the current page is different from clicking away.
            // Only a surviving editor can cancel its draft on focus loss.
            Task { @MainActor [weak self] in
                guard let self, let window = self.window, window.firstResponder !== self else { return }
                self.input?.cancel()
            }
            return true
        }

        // Normalize before AppKit records the replacement range. Rewriting
        // the whole string afterwards can make Undo erase the next letter.
        func textView(_ view: NSTextView, shouldChangeTextIn range: NSRange, replacementString text: String?) -> Bool {
            guard let text, !view.hasMarkedText() else { return true }
            let line = EditableTitleDraft.singleLine(text)
            guard line != text else { return true }
            view.insertText(line, replacementRange: range)
            return false
        }

        func textDidChange(_: Notification) {
            if !self.hasMarkedText() { self.input?.text = self.string }
        }

        func textView(_ view: NSTextView, doCommandBy command: Selector) -> Bool {
            guard !view.hasMarkedText(), let input else { return false }
            switch command {
            case #selector(NSResponder.insertNewline(_:)): input.submit()
            case #selector(NSResponder.cancelOperation(_:)): input.cancel()
            case #selector(NSResponder.insertTab(_:)): view.window?.selectNextKeyView(nil)
            case #selector(NSResponder.insertBacktab(_:)): view.window?.selectPreviousKeyView(nil)
            default: return false
            }
            return true
        }
    }
}
