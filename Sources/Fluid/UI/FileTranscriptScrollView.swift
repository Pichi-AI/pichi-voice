import AppKit

/// Pichi: as wide as its scroll view. A scroll bar that always shows stands in the margin of the text, as in `TranscriptPage`,
/// and the text never learns of a narrower page: a new width breaks the lines of many hours anew and moves the reader.
private final class FileTranscriptClipView: NSClipView {
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(NSSize(width: self.superview?.bounds.width ?? newSize.width, height: newSize.height))
    }
}

final class FileTranscriptScrollView: NSScrollView {
    /// Pichi: the text view shared by every transcript corrected in place. It is read-only until its owner turns correction on.
    let transcriptView = DictionarySelectableTextView(frame: .zero)
    private var displayedID: UUID?
    private var displayedText: String?
    private var displayedStyle: [NSAttributedString.Key: NSObject] = [:]

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        self.configure()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        self.configure()
    }

    private func configure() {
        self.contentView = FileTranscriptClipView()
        self.hasVerticalScroller = true
        self.useFluidScrollbarSize()
        self.autohidesScrollers = true
        self.drawsBackground = false
        self.borderType = .noBorder
        self.transcriptView.isEditable = false
        self.transcriptView.isSelectable = true
        self.transcriptView.isRichText = false
        self.transcriptView.allowsUndo = false
        self.transcriptView.drawsBackground = false
        self.transcriptView.isVerticallyResizable = true
        self.transcriptView.isHorizontallyResizable = false
        self.transcriptView.autoresizingMask = [.width]
        self.transcriptView.textContainer?.widthTracksTextView = true
        self.transcriptView.textContainer?.lineFragmentPadding = 0
        self.transcriptView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        self.transcriptView.layoutManager?.allowsNonContiguousLayout = true
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 4
        self.transcriptView.defaultParagraphStyle = paragraph
        self.transcriptView.setAccessibilityLabel(AppLocalization.text("Transcript"))
        self.documentView = self.transcriptView
        // It takes the height of a line on its way in, and grows upwards as long as this view does not know that text runs down.
        self.transcriptView.setFrameOrigin(.zero)
    }

    /// A page that got wider by exactly the bar asks its clip view for the size it already has, and nothing tells the text.
    override func tile() {
        super.tile()
        guard self.contentView.frame.width != self.bounds.width else { return }
        self.contentView.setFrameSize(NSSize(width: self.bounds.width, height: self.contentView.frame.height))
    }

    func display(entryID: UUID, text: String, font: NSFont, color: NSColor, inset: CGFloat) {
        let insets = NSSize(width: inset, height: inset)
        if self.transcriptView.textContainerInset != insets { self.transcriptView.textContainerInset = insets }
        let style: [NSAttributedString.Key: NSObject] = [
            .font: font, .foregroundColor: color, .paragraphStyle: self.transcriptView.defaultParagraphStyle ?? .default,
        ]
        let isSameEntry = self.displayedID == entryID
        guard !isSameEntry || self.displayedText != text || self.displayedStyle != style else { return }
        self.displayedID = entryID
        self.displayedText = text
        self.displayedStyle = style
        self.transcriptView.updateDisplayedText(NSAttributedString(string: text, attributes: style))
        // A corrected transcript keeps the reader's place. Another one starts at its top.
        guard !isSameEntry else { return }
        self.transcriptView.setSelectedRange(NSRange(location: 0, length: 0))
        self.contentView.scroll(to: .zero)
        self.reflectScrolledClipView(self.contentView)
    }
}
