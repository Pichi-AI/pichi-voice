import AppKit

extension DictationTextTarget {
    /// A field editor can move to a different control while AI is working. Keep the
    /// original control and selection as well as the AX identity of the destination.
    struct RepeatedEditor {
        private weak var window: NSWindow?
        private weak var editor: NSTextView?
        private weak var control: NSView?
        private var text: String?
        private var selection: NSRange?

        init(window: NSWindow?) {
            guard let window, let editor = window.firstResponder as? NSTextView,
                  let control = Self.permittedControl(editor, in: window) else { return }
            self.window = window
            self.editor = editor
            self.control = control
            self.text = editor.string
            self.selection = editor.selectedRange()
        }

        private static func permittedControl(_ editor: NSTextView, in window: NSWindow) -> NSView? {
            guard editor.isEditable else { return nil }
            let control: NSView
            if editor.isFieldEditor {
                guard let field = editor.delegate as? NSTextField, field.currentEditor() === editor,
                      field.isEnabled, field.isEditable, !(field is NSSecureTextField) else { return nil }
                control = field
            } else {
                control = editor.enclosingScrollView ?? editor
            }
            guard SidebarSearchField.owns(editor, in: window) || DictationTextTarget.accepts(editor)
                || DictionaryRepeatTarget.owns(control, in: window) else { return nil }
            return control
        }

        func refusal(for editor: NSTextView, in window: NSWindow) -> TextDeliveryFailure? {
            guard let text else { return .noEditableTarget }
            guard self.window === window, self.editor === editor, let control, Self.permittedControl(editor, in: window) === control,
                  text == editor.string, self.selection == editor.selectedRange() else { return .targetUnavailable }
            return nil
        }
    }

    /// Puts dictated text into the focused field of the app's own window. The result says why the text has
    /// no place. Only live dictation can leave delivery to a field's own finalText subscription.
    static func deliver(
        _ text: String,
        recordingFocus: TypingService.CapturedFocusTarget?,
        repeatedEditor: RepeatedEditor? = nil,
        window: NSWindow? = NSApp.keyWindow,
        isStillFocused: @MainActor (TypingService.CapturedFocusTarget) -> Bool = { TypingService.isExactFocusTargetActive($0) }
    ) -> TextDeliveryFailure? {
        guard let window, let editor = window.firstResponder as? NSTextView, editor.isEditable else { return .noEditableTarget }
        if let repeatedEditor {
            guard !text.isEmpty else { return .emptyText }
            if let failure = repeatedEditor.refusal(for: editor, in: window) { return failure }
        } else if !SidebarSearchField.owns(editor, in: window), !Self.accepts(editor) {
            return nil
        }
        guard let recordingFocus, recordingFocus.pid == ProcessInfo.processInfo.processIdentifier, isStillFocused(recordingFocus)
        else { return .targetUnavailable }
        editor.insertText(text, replacementRange: editor.selectedRange())
        return nil
    }
}
