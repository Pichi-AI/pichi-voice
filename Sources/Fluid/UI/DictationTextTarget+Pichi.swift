import AppKit

extension DictationTextTarget {
    /// Puts dictated text into the focused field of the app's own window. The result says why the text has
    /// no place, so that dictation reports it like in any other app; `nil` means it was written, or the
    /// field takes the dictation itself, as the dictionary fields do.
    static func deliver(
        _ text: String,
        recordingFocus: TypingService.CapturedFocusTarget?,
        window: NSWindow? = NSApp.keyWindow,
        isStillFocused: @MainActor (TypingService.CapturedFocusTarget) -> Bool = TypingService.isExactFocusTargetActive
    ) -> TextDeliveryFailure? {
        guard let window, let editor = window.firstResponder as? NSTextView, editor.isEditable else { return .noEditableTarget }
        guard SidebarSearchField.owns(editor, in: window) || Self.accepts(editor) else { return nil }
        guard let recordingFocus, recordingFocus.pid == ProcessInfo.processInfo.processIdentifier, isStillFocused(recordingFocus)
        else { return .targetUnavailable }
        editor.insertText(text, replacementRange: editor.selectedRange())
        return nil
    }
}
